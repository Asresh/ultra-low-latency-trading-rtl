"""Native MoldUDP snapshot book fixture and independent order-level scoreboard."""

import argparse
from collections import Counter, defaultdict
from dataclasses import replace
from itertools import zip_longest
from pathlib import Path
import random
from zlib import crc32

from mold_snapshot_image import Order
from wire_codec import (
    ADD, COMMON, EXECUTE, EXECUTE_PRICE, MASK64, QUANTITY, REPLACE, decode_itch,
    make_packet, words,
)

APPLIED, NON_BOOK, UNSEEDED, BLOCKED, BAD_ROUTE, BAD_SEQUENCE, BAD_EVENT, MISSING, \
    DUPLICATE, BAD_LOCATE, BAD_QUANTITY, FULL = range(12)
FOUND, MISS, NO_SNAPSHOT, FENCED, QUARANTINED, BAD_QUERY = range(6)
ADMINISTRATIVE = b"SRHYLVWKJhPQBIN"
CORRECTION = b"RESOURCE01"
PEER = b"PEERBOOK01"
ORIGINAL = b"OLDBOOK001"
RESNAPSHOT = b"NEWBOOK001"
LATE_GAP = b"LATEGAP001"


def itch(kind, ref, locate=15, *, side="B", shares=1, price=1, new_ref=0):
    base = kind.encode() + COMMON.pack(locate, 43, bytes.fromhex("000012345678"), ref)
    if kind in "AF":
        return base + ADD.pack(ord(side), shares, b"TEST    ", price) + (b"ABCD" if kind == "F" else b"")
    if kind == "E":
        return base + EXECUTE.pack(shares, 65891)
    if kind == "C":
        return base + EXECUTE.pack(shares, 65892) + EXECUTE_PRICE.pack(ord("N"), price)
    if kind == "X":
        return base + QUANTITY.pack(shares)
    if kind == "U":
        return base + REPLACE.pack(new_ref, shares, price)
    return base


class OrderBook:
    """Order references are dictionary keys. Price levels are computed at read time."""

    def __init__(self, capacity):
        self.capacity = capacity
        self.load(0, 0, ())

    def load(self, epoch, sequence, rows):
        self.epoch = epoch
        self.sequence = sequence
        self.orders = {row.reference: row for row in rows}
        self.first_fault = (0, 0)

    def classify(self, epoch, event):
        if self.epoch == 0:
            return UNSEEDED, None
        if self.first_fault[0]:
            return BLOCKED, None
        if epoch != self.epoch:
            return BAD_ROUTE, None
        if event.sequence != self.sequence:
            return BAD_SEQUENCE, None
        if event.result:
            if event.result == 1 and event.kind in ADMINISTRATIVE:
                return NON_BOOK, None
            return BAD_EVENT, None
        order = self.orders.get(event.reference)
        kind = chr(event.kind)
        if kind in "AF":
            if not event.reference or event.side not in b"BS":
                return BAD_EVENT, None
            if not event.price or not event.shares:
                return BAD_QUANTITY, None
            if order:
                return DUPLICATE, None
            if len(self.orders) == self.capacity:
                return FULL, None
            return APPLIED, Order(event.reference, event.locate, chr(event.side), event.price, event.shares)
        if kind not in "DEXCU":
            return BAD_EVENT, None
        if order is None:
            return MISSING, None
        if order.locate != event.locate:
            return BAD_LOCATE, None
        if kind == "D":
            return APPLIED, None
        if kind == "U":
            if not event.replacement:
                return BAD_EVENT, None
            if event.replacement in self.orders:
                return DUPLICATE, None
            if not event.price or not event.shares:
                return BAD_QUANTITY, None
            return APPLIED, replace(order, reference=event.replacement, shares=event.shares, price=event.price)
        if not 0 < event.shares <= order.shares:
            return BAD_QUANTITY, None
        residual = order.shares - event.shares
        return APPLIED, replace(order, shares=residual) if residual else None

    def apply(self, epoch, event):
        status, changed = self.classify(epoch, event)
        ref = event.reference
        if status in (APPLIED, NON_BOOK):
            self.sequence = (self.sequence + 1) & MASK64
        if status == APPLIED:
            self.orders.pop(ref, None)
            if changed:
                self.orders[changed.reference] = changed
                ref = changed.reference
        if status >= BAD_ROUTE:
            self.first_fault = (status, event.sequence)
        return ref, status, changed.shares if changed else 0

    def view(self, reference, level, locate, side, blocked):
        identity = (self.epoch, self.sequence, len(self.orders))
        empty = (0, 0, 0, 0, 0, 0)
        if level and side not in b"BS":
            return BAD_QUERY, *identity, *empty, *self.first_fault
        if blocked or self.first_fault[0]:
            return blocked or QUARANTINED, *identity, *empty, *self.first_fault
        if self.epoch == 0:
            return NO_SNAPSHOT, *identity, *empty, *self.first_fault
        if not level:
            order = self.orders.get(reference)
            if order is not None:
                row = 1, order.reference, order.locate, ord(order.side), order.price, order.shares
                return FOUND, *identity, *row, *self.first_fault
        else:
            levels = defaultdict(list)
            for order in self.orders.values():
                if order.locate == locate and ord(order.side) == side:
                    levels[order.price].append(order.shares)
            if levels:
                inside = (max if side == ord("B") else min)(levels)
                row = len(levels[inside]), 0, locate, side, inside, sum(levels[inside])
                return FOUND, *identity, *row, *self.first_fault
        return MISS, *identity, *empty, *self.first_fault


class Fixture:
    def __init__(self, *, orders, seed):
        self.rng = random.Random(seed)
        self.capacity = orders
        self.books = [OrderBook(orders) for _ in range(3)]
        self.wire = {}
        self.steps = []
        self.gold = []
        self.part = 0
        self.tag = 0
        self.tx = 0
        self.done = 0
        self.receipts = 0

    @staticmethod
    def line(code, *values):
        return " ".join((code, *(f"{value:x}" for value in values)))

    def command(self, code, *values):
        self.steps.append(self.line(code, *values))

    def expect(self, code, *values):
        self.gold.append(self.line(code, self.part, *values))

    def gate(self, kind, is_ready):
        self.command("G", kind, int(is_ready))

    def wait(self, kind, count):
        self.command("C", kind, count)

    def settle(self):
        self.wait(2, self.receipts)
        self.wait(3, self.tag)

    def lookup(self, slot, ref=0, *, locate=0, side="B", level=False, blocked=0, wait=True):
        self.tag += 1
        side = ord(side)
        self.command("L", self.tag, slot, int(level), ref, locate, side)
        if slot == len(self.books):
            state = (BAD_QUERY,) + (0,) * 11
        else:
            state = self.books[slot].view(ref, level, locate, side, blocked)
        self.expect("Q", self.tag, slot, int(level), *state)
        if wait:
            self.wait(3, self.tag)

    def snapshot(self, slot, expected_epoch, token, seq, rows=(), raw=None):
        self.tx += 1
        payload = tuple(word for row in rows for word in row.rows()) if raw is None else tuple(raw)
        crc = crc32(b"".join(payload))
        self.command("B", self.tx, slot, expected_epoch, int.from_bytes(token, "big"), seq,
                     len(payload), crc, 0, 2)
        for index, word in enumerate(payload):
            self.command("W", self.tx, int.from_bytes(word, "little"), int(index == len(payload)-1))
        return self.tx, slot, expected_epoch + 1, token, seq, rows, crc

    def complete(self, snapshot, *, status=0, buffered=0, wait=True, observed=None):
        tx, slot, epoch, token, seq, rows, crc = snapshot
        installed = status in (0, 8)
        committed = status in (0, 8)
        if committed:
            self.books[slot].load(epoch, seq, rows)
            self.expect("C", tx, slot, epoch, seq)
        if installed:
            self.wire[slot] = (token, epoch, seq)
        self.done += 1
        if observed is None:
            observed = epoch if installed else epoch - 1
        self.expect("D", tx, slot, status, observed, int(installed), int(committed), buffered, crc)
        if wait:
            self.wait(1, self.done)

    def packet(self, slot, *payloads, lane=None, copy=False, wait=True, deferred=False):
        token, epoch, first = self.wire[slot]
        lane = self.rng.randrange(2) if lane is None else lane
        datagram = make_packet(token, first, payloads)
        for chosen in (lane, 1-lane) if copy else (lane,):
            for beat, keep, start, end in words(datagram, self.rng):
                self.command("F", chosen, slot, beat, keep, 2*start+end)
        decoded = [decode_itch((first+i) & MASK64, body) for i, body in enumerate(payloads)]
        for record in decoded:
            self.expect("N", slot, epoch, record.bits())
        self.wire[slot] = token, epoch, (first+len(payloads)) & MASK64
        if deferred:
            return epoch, decoded
        self.accept(slot, epoch, decoded, wait=wait)
        return epoch, decoded

    def accept(self, slot, epoch, decoded, *, wait=True):
        for record in decoded:
            ref, status, remaining = self.books[slot].apply(epoch, record)
            self.receipts += 1
            self.expect("R", slot, epoch, record.sequence, record.kind, ref, status, remaining)
        if wait:
            self.wait(2, self.receipts)

    def routed_gap(self, slot, epoch, sequence):
        word = decode_itch(sequence, itch("D", 300)).bits()
        self.command("J", slot, epoch, word)
        self.expect("N", slot, epoch, word)

    def reset(self):
        self.command("X")
        self.part += 1
        self.books = [OrderBook(self.capacity) for _ in range(3)]
        self.wire = {}
        self.tx = 0

    def baseline(self):
        self.lookup(0, 900)
        self.lookup(3, 900)
        self.lookup(1, level=True, side="?")
        one = Order(10, 15, "B", 900, 13)
        two = Order(11, 15, "S", 920, 22)
        peer = Order(10, 91, "S", 700, 35)
        self.complete(self.snapshot(0, 0, ORIGINAL, 99, (one, two)))
        self.complete(self.snapshot(1, 0, PEER, 10, (peer,)))
        self.command("M", 3, 0, 0, 0, 0)
        self.lookup(0, 10)
        self.lookup(1, 10)
        self.lookup(0, locate=15, level=True)
        self.lookup(0, locate=15, level=True, side="S")

        # Both feed copies describe the same sequence. Only one update reaches the book.
        self.gate(1, False)
        self.packet(0, itch("A", 20, shares=8, price=900), lane=0, copy=True, wait=False)
        self.wait(0, 20)
        self.gate(1, True)
        self.settle()
        self.lookup(0, locate=15, level=True)

        # A correct wire CRC does not make an unsorted list a valid book image.
        payload = (*two.rows(), *one.rows())
        bad = self.snapshot(0, 1, RESNAPSHOT, 550, raw=payload)
        self.complete(bad, status=6)
        self.command("M", 3, 0, 0, 0, 3)
        self.packet(0, itch("X", 10, shares=3))
        self.lookup(0, 10)

    def cutover(self):
        rows = (
            Order(30, 15, "B", 931, 20), Order(31, 15, "S", 940, 26),
            Order(32, 15, "B", 932, 9),
        )
        self.gate(0, False)
        self.gate(3, False)
        staged = self.snapshot(0, 1, RESNAPSHOT, MASK64-1, rows)
        self.lookup(0, 10)  # Stage rows are private and the old book can still answer.
        self.wait(4, 8)
        self.command("M", 2, 0, 1, 0, 0)
        self.lookup(0, 30, blocked=FENCED)
        self.packet(1, itch("E", 10, 91, shares=3), lane=1)
        self.lookup(1, 10)
        # The receiver is now on the new epoch although the book has yet to publish.
        self.wire[0] = RESNAPSHOT, 2, MASK64-1
        epoch, pending = self.packet(0, itch("C", 30, shares=3, price=4_000), itch("D", 31),
                                     itch("U", 32, new_ref=33, shares=28, price=931),
                                     itch("F", 34, side="S", shares=7, price=980),
                                     lane=0, deferred=True)
        self.wait(5, 4)
        self.lookup(0, locate=15, level=True, blocked=FENCED)
        self.gate(0, True)
        self.complete(staged, buffered=4, wait=False)
        self.wire[0] = RESNAPSHOT, 2, 2
        self.accept(0, epoch, pending)
        self.gate(3, True)
        self.wait(1, self.done)
        self.command("M", 3, 0, 0, 0, 0)
        self.lookup(0, locate=15, level=True)
        self.lookup(0, locate=15, level=True, side="S")
        self.lookup(0, 31)
        self.lookup(0, 32)
        self.lookup(0, 33)
        self.lookup(0, 30)  # Execute with price leaves resting price at 931.

        self.packet(0, b"P"+bytes(43), itch("X", 30, shares=99), itch("D", 33))
        self.command("M", 2, 1, 0, 0, 0)
        self.lookup(0, 30)
        self.lookup(1, 10)

        # Expect an epoch above native: stage validates, but native installation rejects.
        broken = self.snapshot(1, 2, PEER, 800, (Order(41, 90, "S", 50, 80),))
        self.complete(broken, status=7, observed=1)
        self.command("M", 0, 1, 0, 2, 0)
        self.lookup(1, 10, blocked=QUARANTINED)
        self.complete(self.snapshot(1, 1, PEER, 801, ()))
        self.lookup(1, 10)
        self.complete(self.snapshot(0, 2, CORRECTION, 1_000, ()))
        self.command("M", 3, 0, 0, 0, 0)
        self.lookup(0, 30)

    def random_events(self, count):
        next_ref = 100_000
        for _ in range(count):
            slot = self.rng.randrange(2)
            book = self.books[slot]
            active = tuple(book.orders.values())
            if not active or len(active) < self.capacity and self.rng.randrange(3) == 0:
                next_ref += 1
                body = itch(self.rng.choice("AF"), next_ref, self.rng.choice((15, 16)),
                            side=self.rng.choice("BS"), shares=self.rng.choice((1, 30, 0xffffffff)),
                            price=self.rng.choice((70, 75, 80)))
                ref = next_ref
            else:
                order = self.rng.choice(active)
                ref = order.reference
                kind = self.rng.choice("DEECXU")
                next_ref += 1
                body = itch(kind, ref, order.locate, shares=self.rng.randint(1, order.shares),
                            price=self.rng.choice((60, 70, 80)), new_ref=next_ref)
                if kind == "U":
                    ref = next_ref
            self.packet(slot, body, copy=self.rng.randrange(9) == 0)
            self.lookup(slot, ref)
            self.lookup(slot, level=True, locate=self.rng.choice((15, 16)), side=self.rng.choice("BS"))

    def rejected_updates(self):
        first = (Order(601, 15, "B", 75, 0xffffffff), Order(602, 15, "B", 75, 0xffffffff))
        additional = tuple(Order(603+i, 15, "S", 80, 80+i) for i in range(self.capacity-2))
        all_rows = first + additional
        stage = self.snapshot(2, 0, ORIGINAL, 600, raw=first[0].rows()[:1])
        self.complete(stage, status=6)
        self.command("M", 3, 0, 0, 0, 1)
        invalid_key = bytearray(first[0].rows()[0])
        invalid_key[11] = 0xeb
        stage = self.snapshot(2, 0, ORIGINAL, 600, raw=(bytes(invalid_key), first[0].rows()[1]))
        self.complete(stage, status=6)
        self.command("M", 3, 0, 0, 0, 3)
        invalid_value = bytes(16)
        stage = self.snapshot(2, 0, ORIGINAL, 600, raw=(first[0].rows()[0], invalid_value))
        self.complete(stage, status=6)
        self.command("M", 3, 0, 0, 0, 4)
        for epoch, body in enumerate((
            itch("A", 900, shares=1, price=75),
            itch("A", 601, shares=1, price=75),
            itch("U", 601, new_ref=602, shares=1, price=77),
            itch("D", 601, 16),
            itch("D", 900),
            itch("A", 901, side="?", shares=1, price=75),
            b"A",
            b"Z",
        )):
            self.complete(self.snapshot(2, epoch, ORIGINAL, 600, all_rows))
            self.lookup(2, locate=15, level=True)
            self.lookup(2, locate=15, level=True, side="S")
            self.packet(2, body, itch("D", 601))
            self.lookup(2, 601)
            self.lookup(1, locate=91, side="S", level=True)
        self.complete(self.snapshot(2, 8, PEER, 800, ()))
        self.lookup(2, 601)

    def concurrent_io(self):
        # Align a read with a real decoded write and hold the read on its old version.
        ref = 9_000_000
        epoch, pending = self.packet(2, itch("A", ref, 42, shares=130, price=92), deferred=True)
        self.wait(7, 1)
        self.gate(2, False)
        self.lookup(2, ref, wait=False)
        self.accept(2, epoch, pending)
        self.wait(0, 8)
        self.gate(2, True)
        self.settle()
        self.lookup(2, ref)

    def late_gap(self):
        self.gate(0, False)
        closed = self.snapshot(0, 3, LATE_GAP, 420, (Order(300, 15, "B", 100, 9),))
        self.wait(4, 8)
        self.routed_gap(0, 4, 422)
        self.lookup(0, 300, blocked=FENCED)
        self.gate(0, True)
        self.complete(closed, status=8)
        self.command("M", 6, 0, 0, 1, 0)
        self.lookup(0, 300, blocked=QUARANTINED)
        self.complete(self.snapshot(0, 4, CORRECTION, 99, (Order(301, 15, "B", 21, 9),)))
        self.lookup(0, 301)

    def reset_boundary(self):
        self.gate(2, False)
        # This old response is held during reset and deliberately has no expected output.
        self.tag += 1
        discarded = self.tag
        self.command("L", discarded, 0, 0, 301, 0, ord("B"))
        self.wait(0, 3)
        self.reset()
        self.tag -= 1
        self.gate(2, True)
        self.lookup(0, 301)
        self.complete(self.snapshot(0, 0, ORIGINAL, 99, (Order(301, 15, "S", 31, 14),)))
        self.lookup(0, 301)
        self.settle()


def load(file):
    records = defaultdict(list)
    for line in file.read_text().splitlines():
        token, *values = line.split()
        numbers = tuple(int(value, 16) for value in values)
        # Preserve ordering within an epoch even when the sequence crosses zero.
        if token in ("N", "R"):
            key = token, *numbers[:3]
        else:
            key = token, *numbers[:1]
        records[key].append(numbers)
    return records


def check(directory):
    gold = load(directory / "expected.txt")
    actual = load(directory / "observed.txt")
    for key in sorted(set(gold) | set(actual)):
        for index, (want, got) in enumerate(zip_longest(gold[key], actual[key])):
            if want != got:
                raise ValueError(f"{key} observation {index}: expected {want}, observed {got}")
    count = Counter()
    for key, records in actual.items():
        count[key[0]] += len(records)
    print(f"PASS real book audit: {count['N']} normalized events, {count['R']} exact receipts, "
          f"{count['Q']} readbacks, {count['D']} cutovers, {count['C']} physical publishes")


def build(directory, args):
    if args.orders < 4:
        raise ValueError("native fixture requires at least four orders")
    fixture = Fixture(orders=args.orders, seed=args.seed)
    fixture.baseline()
    fixture.cutover()
    fixture.random_events(args.events)
    if not args.waveform:
        fixture.rejected_updates()
        fixture.concurrent_io()
    else:
        fixture.complete(fixture.snapshot(2, 0, PEER, 800, ()))
    fixture.late_gap()
    fixture.reset_boundary()
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "stimulus.txt").write_text("\n".join(fixture.steps)+"\n")
    (directory / "expected.txt").write_text("\n".join(fixture.gold)+"\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("build", "check"))
    parser.add_argument("directory", type=Path)
    parser.add_argument("--orders", type=int, default=5)
    parser.add_argument("--seed", type=int, default=61291)
    parser.add_argument("--events", type=int, default=128)
    parser.add_argument("--waveform", action="store_true")
    args = parser.parse_args()
    if args.command == "build":
        build(args.directory, args)
    else:
        check(args.directory)


if __name__ == "__main__":
    main()
