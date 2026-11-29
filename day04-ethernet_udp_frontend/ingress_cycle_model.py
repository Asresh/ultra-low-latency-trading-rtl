"""Pin-level model of a validated-frame source and independent class sinks."""

from __future__ import annotations

from collections import Counter, deque
from dataclasses import dataclass
from random import Random

from ingress_queue_model import Configuration, Decision, Frame, Mode, Queues
from net_wire import MacBeat, to_beats


@dataclass(frozen=True)
class Input:
    reset: bool
    meta: int | None
    body: MacBeat | None
    ready_metadata: int
    ready_body: int
    tick: bool
    config: Configuration | None
    snapshot: bool
    stat_class: int
    stat_index: int

    def words(self):
        c = self.config or Configuration(0, 0)
        b = self.body or MacBeat(0, 0, False, False)
        return (
            self.reset, self.meta is not None, self.meta or 0, self.body is not None,
            b.data, b.keep, b.first, b.last, self.ready_metadata, self.ready_body,
            self.tick, self.config is not None, c.lane, c.mode, c.packets, c.bytes,
            c.packet_refill, c.byte_refill, self.snapshot, self.stat_class, self.stat_index,
        )


def pack_lanes(values, width):
    return sum(value << (lane * width) for lane, value in enumerate(values))


@dataclass(frozen=True)
class Output:
    meta_ready: bool
    body_ready: bool
    cfg_ready: bool
    cfg_error: bool
    event: tuple[int, int, int] | None
    metadata: tuple[int | None, ...]
    bodies: tuple[MacBeat | None, ...]
    stat_data: int
    snapshot_id: int

    def words(self):
        empty = MacBeat(0,0,False,False)
        beats = tuple(body or empty for body in self.bodies)
        return (
            self.meta_ready, self.body_ready, self.cfg_ready, self.cfg_error,
            self.event is not None, self.event[0] if self.event else 0, self.event[1] if self.event else 0,
            self.event[2] if self.event else 0,
            pack_lanes((meta is not None for meta in self.metadata),1),
            pack_lanes((meta or 0 for meta in self.metadata),384),
            pack_lanes((body is not None for body in self.bodies),1),
            pack_lanes((beat.data for beat in beats),64), pack_lanes((beat.keep for beat in beats),8),
            pack_lanes((beat.first for beat in beats),1), pack_lanes((beat.last for beat in beats),1),
            self.stat_data,self.snapshot_id,
        )


@dataclass
class Copy:
    info: Frame
    decision: Decision
    remaining: int
    received: bytearray
    generation: int
    corrupt: bool = False

    def advance(self, beat):
        take = min(8,self.remaining)
        shape = (take > 0 and beat.keep == (1 << take)-1 and
                 beat.first == (self.remaining == self.info.length) and beat.last == (self.remaining <= 8))
        self.corrupt |= not shape
        if not self.corrupt and self.decision == Decision.QUEUED:
            self.received.extend(beat.valid_bytes())
        self.remaining -= take

    def finish(self):
        decision = Decision.COPY if self.corrupt and self.decision == Decision.QUEUED else self.decision
        return Frame(self.info.metadata,bytes(self.received)), decision, self.generation


@dataclass
class Reader:
    source: deque
    offered: MacBeat | None = None


class Machine:
    def __init__(self, classes, depth, size, counter_bits):
        self.geometry = (classes, depth, size, counter_bits)
        self.reset()

    def reset(self):
        self.routes = Queues(*self.geometry)
        self.copy = None
        self.readers = [None] * len(self.routes.lanes)
        self.report = None
        self.cfg_error = False
        self.frozen = self.routes.snapshot()
        self.snapshot_id = 0

    def stat(self, key, field):
        if field >= 14:
            return self.frozen[0][field]
        return self.frozen[key][field] if key < len(self.frozen) else 0

    def pins(self, req):
        metadata, bodies = [], []
        for queue, reader in zip(self.routes.lanes,self.readers):
            metadata.append(queue.frames[0].metadata if queue.frames and reader is None and not req.reset else None)
            bodies.append(reader.offered if reader and not req.reset else None)
        return Output(
            not req.reset and self.copy is None and req.config is None,
            not req.reset and self.copy is not None, not req.reset,
            self.cfg_error, self.report, tuple(metadata), tuple(bodies),
            self.stat(req.stat_class,req.stat_index),self.snapshot_id,
        )

    def update_readers(self, req, pins):
        for lane, (queue, reader) in enumerate(zip(self.routes.lanes,self.readers)):
            if reader is None:
                if pins.metadata[lane] is not None and req.ready_metadata >> lane & 1:
                    frame = queue.frames[0]
                    if frame.body:
                        self.readers[lane] = Reader(deque(to_beats(frame.body)))
                    else:
                        queue.retire()
            elif reader.offered is None or req.ready_body >> lane & 1:
                if reader.offered and reader.offered.last:
                    queue.retire()
                    self.readers[lane] = None
                else:
                    reader.offered = reader.source.popleft()

    def step(self, req):
        pins = self.pins(req)
        if req.reset:
            self.reset()
            return pins

        if req.snapshot:
            self.frozen = self.routes.snapshot()
            self.snapshot_id = min(0xffffffff,self.snapshot_id + 1)
        offered = Frame(req.meta,b"") if req.meta is not None and pins.meta_ready else None
        choice = self.routes.result(offered) if offered is not None else None
        self.update_readers(req,pins)
        if req.tick:
            self.routes.refill()
        self.cfg_error = req.config is not None and not self.routes.configure(req.config)
        self.report = None
        completed = None
        if offered is not None:
            self.routes.reserve(offered,choice)
            generation = self.routes.generation(offered)
            if not offered.result and offered.length > 0:
                self.copy = Copy(offered,choice,offered.length,bytearray(),generation)
            else:
                completed = offered, choice, generation
        elif req.body and pins.body_ready:
            self.copy.advance(req.body)
            if req.body.last:
                completed = self.copy.finish()
                self.copy = None
        if completed is not None:
            frame, result, generation = completed
            self.routes.complete(frame,result)
            self.report = int(result), frame.metadata, generation
        return pins


class Traffic:
    def __init__(self, classes, max_payload, token_width, seed):
        self.classes = classes
        self.max_payload = max_payload
        self.tokens = (1 << token_width) - 1
        self.rng = Random(seed)
        self.metrics = Counter()
        self.next_id = 0
        self.reset()

    def reset(self):
        self.header = None
        self.send_now = deque()
        self.waiting_body = deque()
        self.body_offer = None

    def create(self):
        rng = self.rng
        self.next_id += 1
        lane = rng.randrange(self.classes+2) if rng.randrange(6) == 0 else rng.randrange(self.classes)
        result = rng.randrange(1,17) if rng.randrange(11) == 0 else 0
        size = 0 if rng.randrange(8) == 0 else rng.randrange(1,self.max_payload+12)
        self.header = (result << 376) | (lane << 368) | (size << 80) | (self.next_id << 16)
        if not result and size:
            data = bytes(rng.randrange(256) for _ in range(size))
            self.waiting_body.extend(to_beats(data,rng=rng))
            if rng.randrange(8) == 0:
                beat = self.waiting_body[0]
                self.waiting_body[0] = MacBeat(beat.data,beat.keep,False,beat.last)
            elif rng.randrange(9) == 0:
                beat = self.waiting_body.pop()
                self.waiting_body.extend((
                    MacBeat(beat.data,beat.keep,beat.first,False),MacBeat(42,1,False,True),
                ))

    def configuration(self, class_width):
        rng = self.rng
        lane, mode = rng.randrange(1 << class_width), rng.randrange(4)
        if mode != Mode.METERED:
            return Configuration(lane,mode)
        packets, byte_capacity = rng.randint(1,min(self.tokens,7)), rng.randrange(self.tokens+1)
        return Configuration(lane,mode,packets,byte_capacity,
                             rng.randrange(packets+2), rng.randrange(byte_capacity+1))

    def inputs(self, edge, *, class_width):
        rng = self.rng
        reset = edge % 1379 == 0
        if reset:
            self.reset()
        elif self.header is None and not self.send_now and rng.randrange(5):
            self.create()
        if self.body_offer is None and self.send_now and rng.randrange(5):
            self.body_offer = self.send_now[0]
        config = self.configuration(class_width) if not reset and rng.randrange(22) == 0 else None
        meta_ready, body_ready = rng.randrange(1 << self.classes),rng.randrange(1 << self.classes)
        if edge % 517 < 230:
            meta_ready &= ~1
            body_ready &= ~1
        return Input(reset,self.header,self.body_offer,meta_ready,body_ready,bool(rng.randrange(5) == 0),
                     config,bool(rng.randrange(11) == 0),rng.randrange(1 << class_width),rng.randrange(16))

    def consume(self, req, pins):
        if req.reset:
            return
        for lane, (meta, beat) in enumerate(zip(pins.metadata,pins.bodies)):
            self.metrics["metadata"] += meta is not None and bool(req.ready_metadata & (1<<lane))
            self.metrics["bodies"] += beat is not None and bool(req.ready_body & (1<<lane))
        if self.header is not None and pins.meta_ready:
            self.header = None
            self.send_now = self.waiting_body
            self.waiting_body = deque()
        if self.body_offer and pins.body_ready:
            self.body_offer = None
            self.send_now.popleft()
        if pins.event:
            self.metrics[Decision(pins.event[0]).name] += 1
        self.metrics["snapshots"] += req.snapshot
