"""Independent raw ITCH encoder and per-session reference-state oracle."""

import argparse
from collections import Counter
from dataclasses import dataclass, field
from itertools import zip_longest
from pathlib import Path
import random
import struct

from mold_snapshot_image import Order
from staged_book_verify import Fixture, itch, load
from wire_codec import ItchRecord, MASK64, decode_itch, make_packet, words

FOUND, MISS, UNSEEDED, UNAVAILABLE, FAULTED, INVALID, EPOCH_MISMATCH, UNSUBSCRIBED = range(8)
BAD_WIRE, IDENTITY, FULL, CONTINUITY = range(1, 5)
FIRST = b"REFSLOT001"
PEER = b"REFPEER001"
RELOADED = b"REFLOAD001"
NEGATIVE = b"REFBAD0001"
CENTER_INDEX = {ord("Q"): 0, ord("B"): 1, ord("X"): 2}
WIRE_SIZES = dict(S=12, R=39, H=25, Y=20, h=21, W=12)
HEADER = struct.Struct(">cHH6s")
DIRECTORY = struct.Struct(">ccIcc2scccccIc")


def number(value):
    return int.from_bytes(value, "big")


def admin(kind, locate=0, symbol=b"", suffix=b""):
    """Reference wire bytes start after the distinct 11-byte common ITCH prefix."""
    return HEADER.pack(kind.encode(), locate, 0xF981, bytes.fromhex("1245abcd8765")) + symbol + suffix


def directory(locate, symbol, *, production=True, round_lot=0xA2913804):
    details = DIRECTORY.pack(b"Q", b"D", round_lot, b"N", b"C", b"A1",
                             b"P" if production else b"T", b"Y", b"N", b"2", b"Y",
                             0x89122345, b"N")
    return admin("R", locate, symbol, details)


def action(locate, symbol, state="T", reason=b"    "):
    return admin("H", locate, symbol, state.encode()+b" "+reason)


def halt(locate, symbol, market="Q", state="H"):
    return admin("h", locate, symbol, (market+state).encode())


def reference_decode(sequence, payload):
    """Decode the specified fields directly from big-endian wire offsets."""
    kind = chr(payload[0])
    if kind not in WIRE_SIZES:
        return decode_itch(sequence, payload)
    bad = ItchRecord(2, sequence, ord(kind))
    if len(payload) != WIRE_SIZES[kind]:
        return bad
    _, locate, tracking, timestamp = HEADER.unpack_from(payload)
    if kind in "SW":
        symbol, value = b"", payload[11:]
        if locate or value not in (tuple(bytes([code]) for code in b"OSQMEC")
                                  if kind == "S" else (b"1", b"2", b"3")):
            return bad
    else:
        symbol, value = payload[11:19], payload[19:]
        raw_symbol = symbol.rstrip(b" ")
        if not locate or not raw_symbol or any(not 33 <= c <= 126 for c in raw_symbol):
            return bad
        if kind == "R":
            market, quality, lot, lot_only, issue, subtype, auth, *opaque = DIRECTORY.unpack(value)
            valid = lot_only in (b"Y", b"N") and auth in (b"P", b"T")
        elif kind == "H":
            valid = value[0] in b"HPQT"
        elif kind == "Y":
            valid = value[0] in b"012"
        else:
            valid = value[0] in CENTER_INDEX and value[1] in b"HT"
        if not valid:
            return bad
    # 20 suffix bytes split into the shared transport's idle order fields.
    extended = value.ljust(21, b"\0")
    return ItchRecord(
        3, sequence, ord(kind), locate, tracking, number(timestamp),
        number(extended[:8]), number(extended[8:16]), extended[16], number(extended[17:]),
        number(symbol)
    )


@dataclass
class Symbol:
    name: bytes
    metadata: dict = field(default_factory=dict)
    market: dict = field(default_factory=dict)


class Session:
    def __init__(self, capacity, subscription=None):
        self.capacity = capacity
        self.subscription = subscription
        self.install(0, 0)

    def install(self, epoch, start):
        self.epoch = epoch
        self.next = start
        self.first = True
        self.whole_day = False
        self.entries = {}
        self.names = {}
        self.system = 0, 0
        self.breach = 0, 0
        self.fault = 0, 0

    def consume(self, sequence, payload, result):
        assert self.next == sequence
        self.next = (sequence + 1) & MASK64
        first, self.first = self.first, False
        kind = chr(payload[0])
        if self.fault[0] or kind not in WIRE_SIZES:
            return
        if result == 2:
            self.fault = BAD_WIRE, sequence
            return
        if kind in "SW":
            remembered = payload[11], sequence
            if kind == "S":
                self.system = remembered
                self.whole_day |= first and self.system[0] == ord("O")
            else:
                self.breach = remembered
            return
        _, locate, _, _ = HEADER.unpack_from(payload)
        symbol = payload[11:19]
        current = self.entries.get(locate)
        if ((current and current.name != symbol) or
                (symbol in self.names and self.names[symbol] != locate)):
            self.fault = IDENTITY, sequence
            return
        if current is None:
            if self.subscription is not None and locate not in self.subscription:
                return
            if len(self.entries) == self.capacity:
                self.fault = FULL, sequence
                return
            current = self.entries[locate] = Symbol(symbol)
            self.names[symbol] = locate
        if kind == "h":
            current.market[payload[19]] = payload[20], sequence
        else:
            current.metadata[kind] = payload[19:], sequence

    def view(self, epoch, locate, center, unavailable):
        # Flatten a query result, preserving the exact untransformed metadata bytes.
        if center not in CENTER_INDEX or not locate:
            return (INVALID,) + (0,)*22
        status = FOUND
        if not self.epoch:
            status = UNSEEDED
        elif self.epoch != epoch:
            status = EPOCH_MISMATCH
        elif self.fault[0]:
            status = FAULTED
        elif unavailable:
            status = UNAVAILABLE
        elif self.subscription is not None and locate not in self.subscription:
            status = UNSUBSCRIBED
        elif locate not in self.entries:
            status = MISS
        start = status, self.epoch, self.next
        if status not in (FOUND, MISS):
            return (*start, *((0,)*18), *self.fault)
        visible = [0]*8
        files = (0, 0, 0, 0)
        eligible = False
        if status == FOUND:
            current = self.entries[locate]
            record = current.metadata
            raw = [record.get(kind, (b"", 0)) for kind in "RHY"]
            present = sum(1 << index for index, kind in enumerate("RHY") if kind in record)
            known = 7 if self.whole_day else 0
            halted, observed, halt_sequences = 0, 0, 0
            for market, (state, sequence) in current.market.items():
                index = CENTER_INDEX[market]
                mask = 1 << index
                observed |= mask
                known |= mask
                if state == ord("H"):
                    halted |= mask
                halt_sequences |= sequence << (64*index)
            market_clear = (known & ~halted) & (1 << CENTER_INDEX[center])
            eligible = bool(
                self.system[0] == ord("Q") and not self.breach[0] and market_clear and
                raw[0][0][10:11] == b"P" and raw[1][0][:1] == b"T"
            )
            visible = [number(current.name), present, *(number(value) for value, _ in raw),
                       known, observed, halted]
            files = (*(seq for _, seq in raw), halt_sequences)
        return (*start, int(eligible), int(self.whole_day), *visible,
                self.system[0], self.breach[0], self.system[1], self.breach[1], *files, *self.fault)


class ReferenceFixture(Fixture):
    def __init__(self, seed):
        super().__init__(orders=5, seed=seed)
        self.reference = [Session(4), Session(4, {15, 16}), Session(4)]
        self.ref_tag = 0

    def complete(self, snapshot, **options):
        super().complete(snapshot, **options)
        _, slot, epoch, _, sequence, _, _ = snapshot
        if options.get("status", 0) in (0, 8):
            self.reference[slot].install(epoch, sequence)

    def reset(self):
        super().reset()
        for model in self.reference:
            model.install(0, 0)

    def status(self, slot=0, locate=15, market="Q", *, epoch=None, fenced=False, wait=True, record=True):
        self.ref_tag += 1
        center = ord(market)
        model = self.reference[slot] if slot < len(self.reference) else None
        epoch = model.epoch if epoch is None and model else epoch or 0
        self.command("V", self.ref_tag, slot, epoch, locate, center)
        if record:
            row = model.view(epoch, locate, center, fenced) if model else (INVALID,) + (0,)*22
            self.expect("V", self.ref_tag, slot, locate, center, *row)
        if wait:
            self.wait(8, self.ref_tag)

    def wire_batch(self, slot, *payloads, lane=None, copy=False, deferred=False):
        token, epoch, first = self.wire[slot]
        lane = self.rng.randrange(2) if lane is None else lane
        datagram = make_packet(token, first, payloads)
        for feed in (lane, 1-lane) if copy else (lane,):
            for beat, keep, start, end in words(datagram, self.rng):
                self.command("F", feed, slot, beat, keep, 2*start+end)
        records = []
        for offset, payload in enumerate(payloads):
            record = reference_decode((first+offset) & MASK64, payload)
            records.append((payload, record))
            self.expect("N", slot, epoch, record.bits())
        self.wire[slot] = token, epoch, (first+len(payloads)) & MASK64
        if not deferred:
            self.consume(slot, epoch, records)
        return records

    def consume(self, slot, epoch, records):
        for payload, event in records:
            is_reference = chr(event.kind) in WIRE_SIZES
            # The independent order model sees administrative traffic as an
            # ordered no-op regardless of the parsed reference verdict.
            order_input = ItchRecord(1, event.sequence, ord("P")) if is_reference else event
            reference, verdict, remaining = self.books[slot].apply(epoch, order_input)
            self.receipts += 1
            self.expect("R", slot, epoch, event.sequence, event.kind, reference, verdict, remaining)
            self.reference[slot].consume(event.sequence, payload, event.result)
        self.wait(2, self.receipts)

    def baseline(self):
        alpha, bravo = b"NX.A    ", b"PEER    "
        self.status()
        self.status(3)
        self.status(locate=0)
        self.status(market="?")
        self.complete(self.snapshot(0, 0, FIRST, MASK64-2, (Order(51, 15, "B", 1_200, 45),)))
        self.complete(self.snapshot(1, 0, PEER, 50, (Order(51, 15, "S", 1_249, 36),)))
        self.status()
        self.status(epoch=0)
        self.wire_batch(0, admin("S", suffix=b"O"), action(15, alpha, "T", b"IPOE"), copy=True)
        self.status()
        self.wire_batch(0, directory(15, alpha), admin("S", suffix=b"Q"))
        self.status()
        self.lookup(0, 51)
        self.wire_batch(1, directory(15, bravo), action(15, bravo), admin("S", suffix=b"Q"))
        self.status(1)
        self.wire_batch(1, halt(15, bravo, "Q", "T"), halt(15, bravo, "X", "H"))
        self.status(1)
        self.status(1, market="B")
        self.status(1, market="X")
        self.status(1, locate=16)
        self.status(1, locate=25)
        for locate in range(20, 27):
            self.wire_batch(1, directory(locate, f"XX{locate}".encode().ljust(8)))
        self.status(1)
        self.status(1, locate=24)
        self.gate(4, False)
        self.status(wait=False)
        self.wire_batch(0, halt(15, alpha), halt(15, alpha, "B", "H"),
                        admin("Y", 15, alpha, b"1"), itch("E", 51, shares=8))
        self.wire_batch(1, admin("Y", 15, bravo, b"2"), itch("E", 51, shares=3))
        self.lookup(0, 51)
        self.gate(4, True)
        self.wait(8, self.ref_tag)
        self.status()
        self.status(market="X")
        self.status(market="B")
        self.status(1)
        self.wire_batch(0, halt(15, alpha, "Q", "T"), action(15, alpha, "Q", b"MWCQ"))
        self.status()
        self.wire_batch(0, action(15, alpha), admin("Y", 15, alpha, b"0"))
        self.status()
        self.wire_batch(0, admin("W", suffix=b"2"), action(15, alpha, "T", b"MWCQ"))
        self.status()
        self.status(1)
        self.wire_batch(0, admin("S", suffix=b"M"))
        self.status()
        self.wire_batch(0, directory(16, b"TESTING1", production=False), action(16, b"TESTING1"))
        self.status(locate=16)

    def cutover(self):
        alpha = b"NEXT.A  "
        self.gate(4, False)
        self.status(wait=False)
        self.gate(0, False)
        staged = self.snapshot(0, 1, RELOADED, 432, (Order(133, 15, "S", 10, 32),))
        self.wait(4, 8)
        self.wire[0] = RELOADED, 2, 432
        pending = self.wire_batch(0, admin("S", suffix=b"O"), directory(15, alpha),
                                  action(15, alpha), itch("X", 133, shares=9), deferred=True)
        self.wait(5, len(pending))
        self.gate(4, True)
        self.wait(8, self.ref_tag)
        self.status(fenced=True)
        self.status(1)
        self.gate(0, True)
        self.complete(staged, buffered=len(pending), wait=False)
        self.wait(4, 9)
        self.status(epoch=2, fenced=True)
        self.wire[0] = RELOADED, 2, 432+len(pending)
        self.consume(0, 2, pending)
        self.wait(1, self.done)
        self.status(epoch=1)
        self.status()
        self.status(locate=16)
        self.lookup(0, 133)
        self.wire_batch(0, admin("S", suffix=b"Q"))
        self.status()
        self.status(1)

    def stress(self, count):
        symbols = b"NEXT.A  ", b"PEER    "
        for trial in range(count):
            slot = self.rng.randrange(2)
            name = symbols[slot]
            selector = self.rng.randrange(8)
            market = self.rng.choice("QBX")
            if selector == 0:
                wire = directory(15, name, production=bool(trial % 3),
                                 round_lot=self.rng.randrange(1 << 32))
            elif selector == 1:
                wire = action(15, name, self.rng.choice("HPQT"), b"A007")
            elif selector == 2:
                wire = halt(15, name, market, self.rng.choice("HT"))
            elif selector == 3:
                wire = admin("Y", 15, name, self.rng.choice(b"012").to_bytes(1, "big"))
            elif selector == 4:
                wire = admin("S", suffix=self.rng.choice(b"SQMEC").to_bytes(1, "big"))
            elif selector == 5:
                wire = admin("W", suffix=b"3")
            elif selector == 6:
                wire = b"P"+bytes(43)
            else:
                wire = action(15, name)
            self.wire_batch(slot, wire, copy=trial % 11 == 0)
            self.status(slot, market=market)

    def faults(self):
        alpha = b"NEXT.A  "
        self.wire_batch(0, action(15, b"WRONG   "), itch("X", 133, shares=1))
        self.status()
        self.lookup(0, 133)
        self.status(1)
        self.wire_batch(0, action(15, alpha))
        self.status()
        self.complete(self.snapshot(0, 2, RELOADED, 900))
        self.status()
        self.wire_batch(0, action(15, alpha), action(16, alpha))
        self.status()
        self.complete(self.snapshot(0, 3, RELOADED, 1000))
        for locate in range(100, 105):
            self.wire_batch(0, directory(locate, f"S{locate}".encode().ljust(8)))
        self.status(locate=100)
        self.wire_batch(0, itch("F", 868, locate=100, price=7_000, shares=2))
        self.lookup(0, 868)
        # A move of a subscribed symbol to a different locate is a conflict,
        # even when the second locate itself is outside the allowlist.
        self.wire_batch(1, action(67, b"PEER    "))
        self.status(1)
        self.lookup(1, 51)
        failures = [
            action(15, alpha)[:-1],
            directory(15, alpha) + b"X",
            admin("S", 1, suffix=b"Q"),
            admin("W", suffix=b"4"),
            admin("Y", 15, alpha, b"7"),
            admin("Y", 15, b" N.A    ", b"2"),
            action(15, alpha, "?"),
            halt(15, alpha, "?", "T"),
            halt(15, alpha, "Q", "?"),
            action(0, alpha),
            admin("R", 15, alpha, b"QD\0\0\0d Z99ZYY2Y\0\0\0\1N"),
            admin("Y", 15, b"BAD SYMB", b"0"),
        ]
        for epoch, malformed in enumerate(failures):
            # Wrap through a hard reset before its deliberately narrow epoch counter overflows.
            if epoch == 8:
                self.gate(4, False)
                self.status(0, wait=False, record=False)
                self.wait(0, 2)
                self.reset()
                self.ref_tag -= 1
                self.gate(4, True)
                self.status(0)
            previous = self.reference[2].epoch
            self.complete(self.snapshot(2, previous, NEGATIVE, 2_000+20*epoch))
            self.wire_batch(2, malformed, itch("A", 32, shares=13, price=32))
            self.status(2)
            self.lookup(2, 32)


def build(path, seed, count):
    fixture = ReferenceFixture(seed)
    fixture.baseline()
    fixture.cutover()
    fixture.stress(count)
    fixture.faults()
    path.mkdir(parents=True, exist_ok=True)
    (path/"stimulus.txt").write_text("\n".join(fixture.steps)+"\n")
    (path/"expected.txt").write_text("\n".join(fixture.gold)+"\n")


def check(path):
    expected = load(path/"expected.txt")
    observed = load(path/"observed.txt")
    for key in sorted(set(expected) | set(observed)):
        for index, (want, got) in enumerate(zip_longest(expected[key], observed[key])):
            if want != got:
                raise ValueError(f"{key} record {index}: expected {want}, observed {got}")
    counts = Counter()
    for key, rows in observed.items():
        counts[key[0]] += len(rows)
    print(f"PASS native status audit: {counts['N']} raw decoded events, {counts['V']} reference queries, "
          f"{counts['R']} book receipts, {counts['Q']} book queries, {counts['C']} epoch publishes")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("build", "check"))
    parser.add_argument("output", type=Path)
    parser.add_argument("--seed", type=int, default=90153)
    parser.add_argument("--events", type=int, default=96)
    args = parser.parse_args()
    if args.command == "build":
        build(args.output, args.seed, args.events)
    else:
        check(args.output)


if __name__ == "__main__":
    main()
