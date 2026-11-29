"""Independent full-port oracle for generation-fenced consolidated venue quotes."""

from argparse import ArgumentParser
from collections import Counter
from dataclasses import dataclass, replace
from pathlib import Path
from random import Random
from zlib import crc32

PRICE_W, QTY_W, TIME_W, SEQ_W, TAG_W, EPOCH_W = 10, 7, 6, 5, 16, 3
TICK_MOD = 1 << TIME_W
SEQ_MOD = 1 << SEQ_W
LAST_EPOCH = (1 << EPOCH_W) - 1

BEGIN, ROW, SEAL, ABORT, QUOTE, DELETE, HEARTBEAT, FENCE = range(8)
OK, BAD_VENUE, BAD_KEY, SHAPE, EPOCH, BUSY, NO_IMAGE, BAD_ROW, CRC = range(9)
PAUSED, DUPLICATE, GAP, CONFLICT, EXHAUSTED = range(9, 14)


@dataclass(frozen=True)
class Command:
    op: int = 0
    venue: int = 0
    instrument: int = 0
    tag: int = 0
    epoch: int = 0
    sequence: int = 0
    present: bool = False
    bid: int = 0
    ask: int = 0
    bid_qty: int = 0
    ask_qty: int = 0
    crc: int = 0

    def has_values(self):
        return any((self.bid, self.ask, self.bid_qty, self.ask_qty))

    def good_quote(self):
        sides = all(bool(price) == bool(qty) for price, qty in
                    ((self.bid, self.bid_qty), (self.ask, self.ask_qty)))
        return sides and (self.bid or self.ask) and not (
            self.bid and self.ask and self.bid > self.ask
        )


@dataclass(frozen=True)
class Query:
    instrument: int = 0
    age: int = 0
    tag: int = 0


@dataclass(frozen=True)
class Row:
    bid: int
    ask: int
    bid_qty: int
    ask_qty: int
    captured: int
    sequence: int


class Venue:
    def __init__(self):
        self.epoch = 0
        self.next_sequence = 0
        self.active = False
        self.last = None
        self.quotes = {}


class Image:
    def __init__(self, command, model):
        self.venue = command.venue
        self.epoch = command.epoch
        self.cursor = command.sequence
        self.count = 0
        self.crc = crc32(model.canonical_header(command))
        self.quotes = {}


def pack(fields):
    word = 0
    for value, bits in fields:
        word = (word << bits) | (int(value) & ((1 << bits) - 1))
    return word


def canonical_row(command, instrument_bits, size):
    fields = ((command.instrument, instrument_bits), (command.present, 1),
              (command.bid_qty, QTY_W), (command.ask_qty, QTY_W),
              (command.bid, PRICE_W), (command.ask, PRICE_W))
    return pack(fields).to_bytes(size, "little")


class Reference:
    def __init__(self, instruments, venues):
        self.instruments = instruments
        self.venue_count = venues
        self.iw = instruments.bit_length()
        self.vw = venues.bit_length()
        self.image_bytes = (max(self.iw+1+2*(PRICE_W+QTY_W), self.vw+EPOCH_W+SEQ_W)+7)//8
        self.clear()

    def canonical_header(self, command):
        return pack(((command.venue, self.vw), (command.epoch, EPOCH_W),
                     (command.sequence, SEQ_W))).to_bytes(self.image_bytes, "little")

    def clear(self):
        self.venues = [Venue() for _ in range(self.venue_count)]
        self.image = None
        self.ack = None
        self.stage = None
        self.result = None

    def health(self):
        return sum(venue.active << i for i, venue in enumerate(self.venues))

    def epochs(self):
        return sum(venue.epoch << (EPOCH_W * i) for i, venue in enumerate(self.venues))

    def command_code(self, command):
        if command.venue >= self.venue_count:
            return BAD_VENUE
        venue = self.venues[command.venue]
        op = command.op
        image = self.image if self.image and self.image.venue == command.venue else None
        blank = not (command.present or command.instrument or command.has_values())
        if op == BEGIN:
            if not blank or command.crc:
                return SHAPE
            if self.image:
                return BUSY
            if venue.epoch == LAST_EPOCH:
                return EXHAUSTED
            return OK if command.epoch == venue.epoch + 1 else EPOCH
        if op == ROW:
            if not image:
                return NO_IMAGE
            if command.epoch != image.epoch:
                return EPOCH
            if command.instrument != image.count or command.instrument >= self.instruments:
                return BAD_ROW
            valid_quote = command.good_quote() if command.present else not command.has_values()
            return OK if valid_quote and not (command.sequence or command.crc) else SHAPE
        if op in (SEAL, ABORT, FENCE):
            if not blank or command.sequence or (op != SEAL and command.crc):
                return SHAPE
            if op == FENCE:
                return OK if command.epoch == venue.epoch else EPOCH
            if not image or (op == SEAL and image.count != self.instruments):
                return NO_IMAGE
            if command.epoch != image.epoch:
                return EPOCH
            return CRC if op == SEAL and command.crc != image.crc else OK
        if command.epoch != venue.epoch:
            return EPOCH
        if not venue.active:
            return PAUSED
        if op != HEARTBEAT and command.instrument >= self.instruments:
            return BAD_KEY
        if command.present or command.crc:
            return SHAPE
        if op == QUOTE and not command.good_quote():
            return SHAPE
        if op != QUOTE and (command.has_values() or (op == HEARTBEAT and command.instrument)):
            return SHAPE
        if command.sequence == venue.next_sequence:
            return OK
        if venue.last and venue.last.sequence == command.sequence:
            return DUPLICATE if venue.last == replace(command, tag=0) else CONFLICT
        return GAP

    def command(self, command, tick):
        code = self.command_code(command)
        if code == BAD_VENUE:
            return code, (command.tag, code, command.venue, 0, 0, 0)
        venue = self.venues[command.venue]
        op = command.op
        owned = self.image is not None and self.image.venue == command.venue
        rows = self.image.count if owned else 0
        row = Row(command.bid, command.ask, command.bid_qty, command.ask_qty, tick, command.sequence)
        if code in (GAP, CONFLICT):
            venue.active = False
        elif code == OK:
            if op == BEGIN:
                self.image = Image(command, self)
                venue.active = False
            elif op == ROW:
                self.image.crc = crc32(canonical_row(command, self.iw, self.image_bytes), self.image.crc)
                if command.present:
                    self.image.quotes[command.instrument] = replace(row, sequence=self.image.cursor)
                self.image.count += 1
                rows = self.image.count
            elif op == SEAL:
                venue.epoch = self.image.epoch
                venue.next_sequence = self.image.cursor
                venue.quotes = self.image.quotes
                venue.last = None
                venue.active = True
                self.image = None
            elif op == ABORT:
                self.image = None
            elif op == FENCE:
                venue.active = False
                if owned:
                    self.image = None
            else:
                venue.last = replace(command, tag=0)
                venue.next_sequence = (command.sequence + 1) % SEQ_MOD
                if op == QUOTE:
                    venue.quotes[command.instrument] = row
                elif op == DELETE:
                    venue.quotes.pop(command.instrument, None)
        return code, (command.tag, code, command.venue, venue.epoch, venue.next_sequence, rows)

    def query(self, query, time):
        code = 1 if query.instrument >= self.instruments else 7 if query.age >= TICK_MOD//2 else 0
        active, stale = 0, 0
        bids, asks = [], []
        if code == 0:
            for index, venue in enumerate(self.venues):
                row = venue.quotes.get(query.instrument)
                if not venue.active or row is None:
                    continue
                age = time - row.captured
                if age > query.age:
                    stale |= 1 << index
                else:
                    active |= 1 << index
                    if row.bid:
                        bids.append((-row.bid, index, (1, index, row.bid, row.bid_qty, age, row.sequence)))
                    if row.ask:
                        asks.append((row.ask, index, (1, index, row.ask, row.ask_qty, age, row.sequence)))
        empty = (0, 0, 0, 0, 0, 0)
        bid = min(bids)[-1] if bids else empty
        ask = min(asks)[-1] if asks else empty
        spread = ask[2] - bid[2] if bids and asks else 0
        state = 3 if spread > 0 else 4 if spread == 0 else 5
        if not (bids and asks):
            state = int(bool(bids)) + 2*int(bool(asks))
        return (query.tag, code, state, time % TICK_MOD, active, stale,
                *bid, *ask, spread, self.health(), self.epochs())

    def contribution(self, record, widths):
        return pack(zip(record, widths)) if record is not None else 0


class Tape:
    def __init__(self, instruments, venues, seed):
        self.m = Reference(instruments, venues)
        self.rng = Random(seed)
        self.rows = []
        self.tick = 0
        self.ident = 0
        self.coverage = Counter()
        self.commands = self.queries = self.ack_xfers = self.results = 0

    def new_tag(self):
        self.ident += 1
        return self.ident

    def clock(self, cmd=None, query=None, accept_ack=True, accept_result=True, stride=1, reset=False):
        m = self.m
        self.tick += stride
        cmd_valid, query_valid = cmd is not None, query is not None
        cmd, query = cmd or Command(), query or Query()
        command_room = m.ack is None or accept_ack
        result_room = m.result is None or accept_result
        query_room = m.stage is None or result_room
        command_widths = (3, m.vw, m.iw, TAG_W, EPOCH_W, SEQ_W, 1,
                          PRICE_W, PRICE_W, QTY_W, QTY_W, 32)
        native_side = (1, m.vw, PRICE_W, QTY_W, TIME_W, SEQ_W)
        ack_widths = (TAG_W, 4, m.vw, EPOCH_W, SEQ_W, m.iw)
        result_widths = (TAG_W, 4, 3, TIME_W, m.venue_count, m.venue_count,
                         *native_side, *native_side, PRICE_W+1, m.venue_count,
                         m.venue_count*EPOCH_W)
        command_values = (cmd.op, cmd.venue, cmd.instrument, cmd.tag, cmd.epoch, cmd.sequence,
                          cmd.present, cmd.bid, cmd.ask, cmd.bid_qty, cmd.ask_qty, cmd.crc)
        drive = pack(((reset, 1), (self.tick % TICK_MOD, TIME_W), (cmd_valid, 1),
                      (accept_ack, 1), *zip(command_values, command_widths), (query_valid, 1),
                      (accept_result, 1), (query.instrument, m.iw), (query.age, TIME_W), (query.tag, TAG_W)))
        control = pack(((command_room, 1), (m.ack is not None, 1), (query_room, 1),
                        (m.result is not None, 1), (m.health(), m.venue_count),
                        (m.epochs(), m.venue_count*EPOCH_W)))
        ack_word = m.contribution(m.ack, ack_widths)
        result_word = m.contribution(m.result, result_widths)
        self.rows.append(f"{drive:x} {control:x} {ack_word:x} {result_word:x}")
        if reset:
            m.clear()
            return False, False
        if m.ack is not None and accept_ack:
            self.ack_xfers += 1
        if m.result is not None and accept_result:
            self.results += 1
        if result_room:
            m.result = m.stage
        if query_room:
            m.stage = m.query(query, self.tick) if query_valid else None
            self.queries += query_valid
        if command_room:
            m.ack = None
            if cmd_valid:
                status, m.ack = m.command(cmd, self.tick)
                self.coverage[status] += 1
                self.commands += 1
        return command_room, query_room

    def send(self, op, venue=0, query=None, **fields):
        cmd = Command(op=op, venue=venue, tag=self.new_tag(), **fields)
        cmd_room, query_room = self.clock(cmd, query)
        if not cmd_room or (query is not None and not query_room):
            raise AssertionError("directed transaction unexpectedly stalled")
        return cmd

    def q(self, instrument=0, age=31):
        return Query(instrument, age, self.new_tag())

    def drain(self):
        for _ in range(3):
            self.clock()

    def image(self, venue, epoch, cursor, *, reject=False, price=40, seal_query=None, peer=None):
        header = self.send(BEGIN, venue, epoch=epoch, sequence=cursor)
        if peer is not None:
            owner = self.m.venues[peer]
            self.send(HEARTBEAT, peer, epoch=owner.epoch, sequence=owner.next_sequence, query=self.q())
        if reject:
            self.send(BEGIN, venue, epoch=epoch)
            self.send(ROW, venue, epoch=epoch, instrument=self.m.instruments)
            self.send(SEAL, venue, epoch=epoch)
        check = crc32(self.m.canonical_header(header))
        for i in range(self.m.instruments):
            fields = dict(instrument=i, epoch=epoch, present=i % 2 == 0)
            if fields["present"]:
                fields.update(bid=price+i, ask=price+i+5, bid_qty=3, ask_qty=2)
            row = self.send(ROW, venue, **fields)
            check = crc32(canonical_row(row, self.m.iw, self.m.image_bytes), check)
        if reject:
            self.send(SEAL, venue, epoch=epoch, crc=check ^ 1, query=self.q())
        self.send(SEAL, venue, epoch=epoch, crc=check, query=seal_query)

    def directed(self):
        self.clock(reset=True)
        last = self.m.venue_count - 1
        self.send(FENCE, self.m.venue_count)
        self.send(BEGIN, epoch=2)
        self.send(ROW, epoch=1)
        self.image(0, 1, SEQ_MOD-1, reject=True, seal_query=self.q())
        if last:
            self.image(last, 1, 8, price=88)
        start = dict(epoch=1, sequence=SEQ_MOD-1, bid=61, ask=66, bid_qty=12, ask_qty=17)
        self.send(QUOTE, query=self.q(), **start)
        self.send(QUOTE, **start)
        self.send(QUOTE, **{**start, "bid_qty": 11})
        self.send(HEARTBEAT, epoch=1, sequence=0, query=self.q())
        self.image(0, 2, 5, price=71, seal_query=self.q(), peer=last or None)
        self.send(QUOTE, **start)
        self.send(QUOTE, epoch=2, sequence=5, instrument=self.m.instruments)
        self.send(QUOTE, epoch=2, sequence=5, bid=9)
        self.send(HEARTBEAT, epoch=2, sequence=5, query=self.q())
        self.send(HEARTBEAT, epoch=2, sequence=8, query=self.q())
        self.send(BEGIN, epoch=3, sequence=21)
        self.send(ABORT, epoch=3)
        self.send(BEGIN, epoch=3, sequence=22)
        self.send(FENCE, epoch=2, query=self.q())
        self.send(SEAL, epoch=3)
        self.image(0, 3, 21, price=79)
        if last:
            self.send(DELETE, last, epoch=1, sequence=9, query=self.q())
        for _ in range(25):
            self.clock(query=self.q(), stride=3)
        self.clock(query=self.q(age=32))
        self.clock(query=self.q(instrument=self.m.instruments))
        self.drain()
        for epoch in range(4, LAST_EPOCH + 1):
            self.image(0, epoch, epoch)
        self.send(BEGIN, epoch=0)
        self.drain()
        self.clock(query=self.q(), accept_result=False)
        self.clock(accept_result=False)
        self.clock(query=self.q(), accept_result=False)
        self.clock(accept_result=False, reset=True)
        self.image(0, 1, 2)
        if last:
            self.image(last, 1, 6, price=100)

    def random_command(self):
        m, rng = self.m, self.rng
        lane = rng.randrange(m.venue_count)
        venue = m.venues[lane]
        inline = dict(venue=lane, epoch=venue.epoch, tag=self.new_tag())
        image = m.image
        if image and rng.randrange(3):
            fields = dict(venue=image.venue, epoch=image.epoch, tag=inline["tag"])
            if image.count == m.instruments:
                return Command(SEAL, crc=image.crc, **fields)
            return Command(ROW, instrument=image.count, **fields)
        if not venue.active:
            return Command(BEGIN, sequence=rng.randrange(SEQ_MOD),
                           **{**inline, "epoch": (venue.epoch+1) & LAST_EPOCH})
        choice = rng.randrange(12)
        if choice == 0:
            return Command(FENCE, **inline)
        if choice == 1 and venue.last is not None:
            return replace(venue.last, tag=inline["tag"])
        ins = rng.randrange(m.instruments)
        sequence = (venue.next_sequence + (5 if choice == 2 else 0)) % SEQ_MOD
        if choice in (3, 4):
            return Command(DELETE, instrument=ins, sequence=sequence, **inline)
        if choice == 5:
            return Command(HEARTBEAT, sequence=sequence, **inline)
        price = rng.randint(1, 900)
        return Command(QUOTE, instrument=ins, sequence=sequence, bid=price, ask=price+2,
                       bid_qty=rng.randint(1, 100), ask_qty=rng.randint(1, 100), **inline)

    def run_random(self, cycles):
        m, rng = self.m, self.rng
        cmd = query = None
        for cycle in range(cycles):
            if cycle and cycle % 419 == 0:
                self.clock(reset=True)
                cmd = query = None
                continue
            if cmd is None and rng.randrange(4):
                cmd = self.random_command()
            if query is None and rng.randrange(5):
                query = self.q(rng.randrange(m.instruments+1), rng.randrange(34))
            command_room, query_room = self.clock(
                cmd, query, rng.randrange(5)>0, rng.randrange(4)>0, stride=rng.randrange(4))
            if command_room:
                cmd = None
            if query_room:
                query = None
        self.clock(cmd, query)
        self.drain()


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--instruments", type=int, required=True)
    parser.add_argument("--venues", type=int, required=True)
    parser.add_argument("--seed", type=int, default=211117)
    parser.add_argument("--cycles", type=int, default=1800)
    args = parser.parse_args()
    tape = Tape(args.instruments, args.venues, args.seed)
    tape.directed()
    tape.run_random(args.cycles)
    if set(tape.coverage) != set(range(14)):
        raise AssertionError(f"missing command codes: {sorted(tape.coverage)}")
    args.output.write_text("\n".join(tape.rows) + "\n")
    print(f"Venue oracle {args.instruments}/{args.venues}: {len(tape.rows)} edges, "
          f"{tape.commands} requests, {tape.ack_xfers} acknowledgements, "
          f"{tape.queries} queries, {tape.results} results, {dict(tape.coverage)}")


if __name__ == "__main__":
    main()
