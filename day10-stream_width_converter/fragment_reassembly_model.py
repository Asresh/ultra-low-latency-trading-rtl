"""Independent sparse reference for the fragment-lane reassembly protocol."""

from dataclasses import dataclass


@dataclass(frozen=True)
class Geometry:
    lanes: int = 3
    flows: int = 2
    window: int = 3
    capacity: int = 24
    iw: int = 4
    ow: int = 3
    seq_w: int = 5
    run_w: int = 4

    @property
    def flow_w(self):
        return self.flows.bit_length()

    @property
    def sequence_limit(self):
        return (1 << self.seq_w) - 1


@dataclass(frozen=True)
class Identity:
    flow: int
    run: int
    seq: int


@dataclass(frozen=True)
class Fragment:
    key: Identity
    total: int
    offset: int
    keep: int
    word: int


@dataclass
class Frame:
    total: int
    pieces: dict

    @property
    def complete(self):
        return len(self.pieces) == self.total


class Reassembly:
    def __init__(self, geometry):
        self.g = geometry
        self.reset(0)

    def reset(self, run):
        self.run = run
        self.next = [0] * self.g.flows
        self.closed = set()
        self.frames = {}
        self.reports = [None] * self.g.lanes
        self.drop_report = None
        self.tx_flow = None
        self.tx_offset = 0
        self.next_in = self.next_out = 0

    def active(self, key):
        return self.run and key.run == self.run and key.flow not in self.closed

    def advance(self, flow):
        self.frames.pop((flow, self.next[flow]), None)
        if self.next[flow] < self.g.sequence_limit:
            self.next[flow] += 1
        else:
            self.closed.add(flow)

    def complete(self, flow):
        frame = self.frames.get((flow, self.next[flow]))
        return frame is not None and frame.complete

    def process_drop(self, key):
        if not 0 <= key.flow < self.g.flows:
            return (1, key, 0)
        if not self.active(key) or key.seq != self.next[key.flow]:
            return (2, key, 0)
        if self.complete(key.flow):
            return (3, key, 0)
        pending = self.frames.get((key.flow, key.seq))
        self.advance(key.flow)
        return (0, key, len(pending.pieces) if pending else 0)

    def process_fragment(self, fragment):
        key = fragment.key
        if not 0 <= key.flow < self.g.flows:
            return (3, key, 0)
        if not self.active(key) or key.seq < self.next[key.flow]:
            return (5, key, 0)
        if key.seq >= self.next[key.flow] + self.g.window:
            return (6, key, 0)
        lanes = [lane for lane in range(self.g.iw) if fragment.keep & (1 << lane)]
        if (not lanes or lanes != list(range(len(lanes))) or not 1 <= fragment.total <= self.g.capacity
                or fragment.offset + len(lanes) > fragment.total):
            return (4, key, 0)
        frame_key = (key.flow, key.seq)
        frame = self.frames.get(frame_key)
        if frame is not None and frame.total != fragment.total:
            return (7, key, 0)
        places = {fragment.offset + lane: (fragment.word >> (8 * lane)) & 255 for lane in lanes}
        if frame is None:
            frame = Frame(fragment.total, {})
            self.frames[frame_key] = frame
        shared = places.keys() & frame.pieces.keys()
        if shared:
            if all(frame.pieces.get(offset) == value for offset, value in places.items()):
                return (2, key, len(frame.pieces))
            return (8, key, 0)
        frame.pieces.update(places)
        return (int(frame.complete), key, len(frame.pieces))

    def output(self, flow):
        seq = self.next[flow]
        frame = self.frames[flow, seq]
        count = min(self.g.ow, frame.total - self.tx_offset)
        portion = bytes(frame.pieces[index] for index in range(self.tx_offset, self.tx_offset + count))
        return (Identity(flow, self.run, seq), frame.total, int.from_bytes(portion, "little"),
                (1 << count) - 1, self.tx_offset == 0, self.tx_offset + count == frame.total)

    @staticmethod
    def rotate(start, size):
        return (*range(start, size), *range(start))

    def cycle(self, reset, run, fragments, report_ready, drop, drop_ready, output_ready):
        g = self.g
        if reset:
            self.reset(run)
            return (0, [None]*g.lanes, False, None, None, (0, 0, 0, 0)), {}
        live = sum(1 << (flow*g.window + seq % g.window) for flow, seq in self.frames)
        complete = sum(1 << (flow*g.window + seq % g.window)
                       for (flow, seq), f in self.frames.items() if f.complete)
        next_seq = sum(seq << (flow*g.seq_w) for flow, seq in enumerate(self.next))
        obs = (next_seq, sum(1 << flow for flow in self.closed), live, complete)
        flow = self.tx_flow
        if flow is None:
            flow = next((f for f in self.rotate(self.next_out, g.flows) if self.complete(f)), None)
        tx = self.output(flow) if flow is not None else None
        can_drop = self.drop_report is None or drop_ready
        old_drop = self.drop_report
        if drop_ready:
            self.drop_report = None
        skip_flow = None
        if drop and can_drop:
            self.drop_report = self.process_drop(drop)
            if self.drop_report[0] == 0:
                skip_flow = drop.flow

        old_reports = self.reports.copy()
        chosen = None
        for lane in self.rotate(self.next_in, g.lanes):
            if report_ready & (1 << lane):
                self.reports[lane] = None
            f = fragments[lane]
            if (chosen is None and f is not None and f.key.flow != skip_flow
                    and (old_reports[lane] is None or report_ready & (1 << lane))):
                chosen = lane
        status = None
        if chosen is not None:
            self.reports[chosen] = self.process_fragment(fragments[chosen])
            self.next_in = (chosen + 1) % g.lanes
            status = self.reports[chosen][0]

        if tx:
            if output_ready and tx[-1]:
                self.advance(flow)
                self.next_out = (flow + 1) % g.flows
                self.tx_offset = 0
                self.tx_flow = None
            else:
                self.tx_flow = flow
                if output_ready:
                    self.tx_offset += g.ow
        return (0 if chosen is None else 1 << chosen, old_reports, can_drop, old_drop, tx, obs), {
            "fragment": status, "drop": self.drop_report[0] if drop and can_drop else None,
            "packet": bool(tx and tx[-1] and output_ready),
        }


def pack(*fields):
    bits = 0
    for value, width in fields:
        assert 0 <= value < (1 << width), (value, width)
        bits = (bits << width) | int(value)
    return bits


def vector_lanes(items, width):
    return sum(value << (i*width) for i, value in enumerate(items))


def identity_wire(key, g):
    return ((key.flow, g.flow_w), (key.run, g.run_w), (key.seq, g.seq_w))


def fragment_wire(f, g):
    if f is None:
        return 0
    return pack(*identity_wire(f.key, g), (f.total, 16), (f.offset, 16), (f.keep, g.iw), (f.word, 8*g.iw))


def result_wire(result, g, status_width):
    if result is None:
        return 0
    status, key, count = result
    return pack((1, 1), (status, status_width), *identity_wire(key, g), (count, 16))


def tx_wire(tx, g):
    if tx is None:
        return 0
    key, length, data, keep, first, last = tx
    return pack((1,1), *identity_wire(key,g), (length,16), (data,8*g.ow), (keep,g.ow), (first,1), (last,1))
