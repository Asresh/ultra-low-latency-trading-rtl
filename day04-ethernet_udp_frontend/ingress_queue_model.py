"""Reference policy and packet-level class ownership for the queued UDP receive path."""

from collections import Counter, deque
from dataclasses import dataclass
from enum import IntEnum


class Decision(IntEnum):
    QUEUED = 0
    NATIVE = 1
    CLASS = 2
    LENGTH = 3
    POLICY = 4
    FULL = 5
    COPY = 6


class Mode(IntEnum):
    BYPASS = 0
    CLOSED = 1
    METERED = 2


@dataclass(frozen=True)
class Configuration:
    lane: int
    mode: int
    packets: int = 0
    bytes: int = 0
    packet_refill: int = 0
    byte_refill: int = 0

    def valid(self, classes):
        if not 0 <= self.lane < classes or self.mode not in (Mode.BYPASS, Mode.CLOSED, Mode.METERED):
            return False
        if self.mode == Mode.METERED:
            return 0 < self.packets and self.packet_refill <= self.packets and self.byte_refill <= self.bytes
        return not any((self.packets, self.bytes, self.packet_refill, self.byte_refill))


@dataclass
class Meter:
    configuration: Configuration
    packets: int = 0
    bytes: int = 0
    generation: int = 0

    def change(self, cfg):
        self.configuration = cfg
        self.packets, self.bytes = cfg.packets, cfg.bytes
        self.generation = (self.generation+1) & 65535

    def accepts(self, length):
        mode = self.configuration.mode
        return mode == Mode.BYPASS or (mode == Mode.METERED and self.packets > 0 and self.bytes >= length)

    def tick(self):
        cfg = self.configuration
        self.packets = min(cfg.packets, self.packets + cfg.packet_refill)
        self.bytes = min(cfg.bytes, self.bytes + cfg.byte_refill)

    def charge(self, length):
        if self.configuration.mode == Mode.METERED:
            self.packets -= 1
            self.bytes -= length


@dataclass(frozen=True)
class Frame:
    metadata: int
    body: bytes

    @property
    def result(self):
        return self.metadata >> 376

    @property
    def lane(self):
        return (self.metadata >> 368) & 255

    @property
    def length(self):
        return (self.metadata >> 80) & 65535


class ClassQueue:
    def __init__(self, index, max_counter):
        self.meter = Meter(Configuration(index, Mode.BYPASS))
        self.frames = deque()
        self.counts = Counter()
        self.peak = 0
        self.maximum = max_counter

    def count(self, name, value=1):
        self.counts[name] = min(self.maximum, self.counts[name] + value)

    def observe(self):
        values = ("offers", "queued", "policy", "full", "length", "copy", "delivered", "queued_bytes", "sent_bytes")
        return (
            *(self.counts[key] for key in values),
            len(self.frames), self.peak, self.meter.packets, self.meter.bytes, int(self.meter.configuration.mode),
        )

    def publish(self, frame):
        self.frames.append(frame)
        self.peak = max(self.peak, len(self.frames))
        self.count("queued")
        self.count("queued_bytes", frame.length)

    def retire(self):
        frame = self.frames.popleft()
        self.count("delivered")
        self.count("sent_bytes", frame.length)


class Queues:
    def __init__(self, classes, depth, max_payload, counter_bits=32):
        self.depth = depth
        self.max_payload = max_payload
        self.maximum = (1 << counter_bits) - 1
        self.lanes = [ClassQueue(index, self.maximum) for index in range(classes)]
        self.unmapped = 0
        self.native_drops = 0

    def configure(self, cfg):
        if not cfg.valid(len(self.lanes)):
            return False
        self.lanes[cfg.lane].meter.change(cfg)
        return True

    def result(self, frame):
        if frame.result:
            return Decision.NATIVE
        if frame.lane >= len(self.lanes):
            return Decision.CLASS
        lane = self.lanes[frame.lane]
        if frame.length > self.max_payload:
            return Decision.LENGTH
        if not lane.meter.accepts(frame.length):
            return Decision.POLICY
        if len(lane.frames) >= self.depth:
            return Decision.FULL
        return Decision.QUEUED

    def generation(self, frame):
        if frame.result or frame.lane >= len(self.lanes):
            return 0
        return self.lanes[frame.lane].meter.generation

    def refill(self):
        for lane in self.lanes:
            lane.meter.tick()

    def reserve(self, frame, result):
        if not frame.result and frame.lane < len(self.lanes):
            lane = self.lanes[frame.lane]
            lane.count("offers")
            if result == Decision.QUEUED:
                lane.meter.charge(frame.length)

    def complete(self, frame, decision):
        if decision == Decision.NATIVE:
            self.native_drops = min(self.maximum, self.native_drops + 1)
        elif decision == Decision.CLASS:
            self.unmapped = min(self.maximum, self.unmapped + 1)
        elif decision == Decision.QUEUED:
            self.lanes[frame.lane].publish(frame)
        else:
            self.lanes[frame.lane].count(decision.name.lower())

    def snapshot(self):
        return tuple(
            (*lane.observe(), self.native_drops, self.unmapped) for lane in self.lanes
        )
