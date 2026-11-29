"""Generate credit checkpoint rows and receipts using an independent ledger."""

from argparse import ArgumentParser
from dataclasses import dataclass, replace
from random import Random
from pathlib import Path
from zlib import crc32

from vector_credit_model import Ledger, Progress, Reservation
from vector_credit_vectors import pack


@dataclass(frozen=True)
class Geometry:
    lanes: int
    slots: int
    d: int = 4
    b: int = 8
    g: int = 3
    r: int = 5
    ident: int = 10

    @property
    def lw(self):
        return self.lanes.bit_length()

    @property
    def sw(self):
        return self.slots.bit_length()

    @property
    def row_size(self):
        bits = 2 + self.lw + self.r + self.g + 2 * (self.d + self.b)
        return (bits + 7) // 8


@dataclass(frozen=True)
class Row:
    active: bool = False
    published: bool = False
    lane: int = 0
    run: int = 0
    gen: int = 0
    d: int = 0
    b: int = 0
    rd: int = 0
    rb: int = 0

    def word(self, g):
        values = ((self.active, 1), (self.published, 1), (self.lane, g.lw),
                  (self.run, g.r), (self.gen, g.g), (self.d, g.d),
                  (self.b, g.b), (self.rd, g.d), (self.rb, g.b))
        return pack(values)

    def outstanding(self, g):
        if not self.active:
            if any((self.published, self.lane, self.run, self.d, self.b, self.rd, self.rb)):
                raise ValueError("inactive row is not canonical")
            return 0, 0
        if not (self.published and self.lane < g.lanes and self.run and self.gen):
            raise ValueError("live lease has no published authority")
        if not (self.d and self.b and self.rd <= self.d and self.rb <= self.b):
            raise ValueError("progress outside allocation")
        debt = self.d - self.rd, self.b - self.rb
        if debt == (0, 0):
            raise ValueError("fully retired lease remains active")
        return debt


def tally(g, rows):
    debts = [[0, 0] for _ in range(g.lanes)]
    bad = 0
    for index, row in enumerate(rows):
        try:
            delta = row.outstanding(g)
        except ValueError:
            bad |= 1 << index
            continue
        if row.active:
            for axis in (0, 1):
                debts[row.lane][axis] += delta[axis]
    return tuple(map(tuple, debts)), bad


def receipt(g, ident, rows=(), port=(0, 0), native=(), error=0):
    if rows:
        debts, bad_rows = tally(g, rows)
    else:
        debts, bad_rows = ((0, 0),) * g.lanes, 0
        native = debts
    total = tuple(map(sum, zip(*debts)))
    bad_lanes = sum((actual != expected) << lane
                    for lane, (actual, expected) in enumerate(zip(debts, native)))
    bad_port = int(total[0] != port[0]) | (int(total[1] != port[1]) << 1)
    live = sum(row.active << index for index, row in enumerate(rows))
    crc = crc32(b"".join(row.word(g).to_bytes(g.row_size, "little") for row in rows))
    outcome = error or (3 if bad_rows else 4 if bad_port or bad_lanes else 0)
    fields = ((ident, g.ident), (outcome, 3), (live, g.slots), (bad_rows, g.slots),
              (bad_lanes, g.lanes), (bad_port, 2), (port[0], g.d), (port[1], g.b),
              (total[0], g.d + g.sw), (total[1], g.b + g.sw), (crc, 32))
    return pack(fields)


def emit(stream, *words):
    print(" ".join(f"{v:x}" for v in words), file=stream)


def bounded_rows(g, rng):
    rows = []
    room_d = (1 << g.d) - 1
    room_b = (1 << g.b) - 1
    for _ in range(g.slots):
        generation = rng.randrange(1 << g.g)
        if not (room_d and room_b and rng.randrange(3)):
            rows.append(Row(gen=generation))
            continue
        d, b = rng.randint(1, room_d), rng.randint(1, room_b)
        rd, rb = rng.randrange(d + 1), rng.randrange(b)
        rows.append(Row(True, True, rng.randrange(g.lanes), rng.randrange(1, 1 << g.r),
                        generation or 1, d, b, rd, rb))
        room_d -= d - rd
        room_b -= b - rb
    return rows


def artificial(path, g, seed):
    rng = Random(seed)
    current_id = 0
    with path.open("w", encoding="ascii") as stream:
        for case in range(160):
            flavor = case % 8
            if flavor != 5:
                current_id += 1
            ident = current_id
            delay = rng.randrange(4)
            if flavor in (4, 5):
                delay = 4 if flavor == 4 else 0
                decision = receipt(g, ident, error=2 if flavor == 4 else 1)
                emit(stream, ident, delay, 0, 0, 0, 0, decision, 0)
                continue
            rows = bounded_rows(g, rng)
            lane, _ = tally(g, rows)
            port = tuple(map(sum, zip(*lane)))
            if flavor == 1:
                port = port[0] ^ 1, port[1]
            if flavor == 2:
                lane = ((lane[0][0], lane[0][1] ^ 1), *lane[1:])
            if flavor == 3:
                rows[0] = Row(True, True, 0, 1, 1, 1, 2, 2, 0)
            if flavor == 6:
                rows[0] = Row(run=1, gen=2)
            if flavor == 7:
                rows = [Row(True, True, 0, 1, 1, (1 << g.d) - 1, (1 << g.b) - 1)
                        for _ in range(g.slots)]
            counters = tuple(pack((word[axis], width) for word in reversed(lane))
                             for axis, width in enumerate((g.d, g.b)))
            decision = receipt(g, ident, rows, port, lane)
            emit(stream, ident, delay, *port, *counters, decision, 1)
            emit(stream, *(row.word(g) for row in rows))


def native_rows(ledger):
    for index, generation in enumerate(ledger.generations):
        lease = ledger.live.get(index)
        if lease:
            request = lease.request
            yield Row(True, lease.published, request.lane, request.run, generation,
                      request.descriptors, request.size, lease.descriptor_progress, lease.byte_progress)
        else:
            yield Row(gen=generation)


def native(path):
    g = Geometry(2, 4)
    ledger = Ledger(g.lanes, g.slots, (1 << g.g) - 1, (8, 30), (5, 22))

    def book(slot, lane, run, d, b):
        reply = ledger.reserve(Reservation(slot, lane, run, d, b, 0, 0))
        assert reply[1] == 0
        ledger.publish(*reply)

    def progress(slot, mask, d, b):
        lease = ledger.live[slot]
        answer = ledger.progress(Progress(slot, lease.request.run, lease.generation, mask, d, b, 0))
        assert answer[1] == 0

    def capture(stream, ident):
        rows = tuple(native_rows(ledger))
        native_lanes = tuple(ledger.used(lane) for lane in range(g.lanes))
        emit(stream, *(row.word(g) for row in rows), receipt(g, ident, rows, ledger.used(), native_lanes))

    with path.open("w", encoding="ascii") as stream:
        book(0, 0, 3, 3, 10)
        capture(stream, 1)
        progress(0, 1, 2, 0)
        book(1, 1, 3, 2, 8)
        capture(stream, 2)
        progress(0, 3, 3, 10)
        book(0, 1, 4, 1, 4)
        progress(1, 2, 0, 8)
        emit(stream, receipt(g, 3, error=2))
        capture(stream, 4)
        emit(stream, receipt(g, 4, error=1))
        progress(0, 3, 1, 4)
        progress(1, 3, 2, 8)
        capture(stream, 5)


if __name__ == "__main__":
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("path", type=Path)
    parser.add_argument("--native", action="store_true")
    parser.add_argument("--lanes", type=int, default=3)
    parser.add_argument("--slots", type=int, default=7)
    parser.add_argument("--seed", type=int, default=16383)
    args = parser.parse_args()
    if args.native:
        native(args.path)
    else:
        artificial(args.path, Geometry(args.lanes, args.slots), args.seed)
