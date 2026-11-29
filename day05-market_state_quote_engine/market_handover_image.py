"""Validate and replay a bounded native live-book handover image."""

from dataclasses import asdict, dataclass
from typing import NamedTuple
from zlib import crc32

from market_reference import Command, Config, MarketOrders, Operation, Order, Status

HEADER, ROW, DELTA, DONE = range(4)
OK, BAD_BANK, BAD_ID, WRONG_RUN, UNAVAILABLE, STALE_CONTEXT, LOST_TAIL, FULL, CANCELLED = range(9)


def pack(*fields):
    word = 0
    for value, width in fields:
        if not 0 <= value < (1 << width):
            raise ValueError(f"{value} is outside {width} bits")
        word = word << width | int(value)
    return word


def unpack(word, widths):
    if not 0 <= word < (1 << sum(widths)):
        raise ValueError("noncanonical packed width")
    pieces = []
    for width in reversed(widths):
        pieces.append(word & ((1 << width)-1))
        word >>= width
    return tuple(reversed(pieces))


def canonical_crc(words, width):
    lanes = (width+7)//8
    encoded = bytearray()
    for word in words:
        if type(word) is not int or not 0<=word<1<<width:
            raise ValueError("record exceeds its canonical logical width")
        encoded.extend(word.to_bytes(lanes,"little"))
    return crc32(encoded)


@dataclass(frozen=True)
class Geometry:
    market: Config
    generation: int
    run: int
    tail: int

    @property
    def key_width(self):
        return self.market.banks.bit_length()

    @property
    def id_width(self):
        return self.market.slots.bit_length()

    @property
    def price_width(self):
        return self.market.levels.bit_length()

    @property
    def row_width(self):
        return 2+self.price_width+self.market.quantity_width

    @property
    def delta_width(self):
        return 5+self.market.sequence_width+2*self.id_width+self.price_width+self.market.quantity_width

    def delta(self, cmd, sequence):
        op = Operation(cmd.op)
        if op > Operation.HEARTBEAT:
            raise ValueError("native operation is outside the continuous tail")
        return pack((op,4), (sequence,self.market.sequence_width),
                    (cmd.order_id if op != Operation.HEARTBEAT else 0,self.id_width),
                    (cmd.new_id if op == Operation.REPLACE else 0,self.id_width),
                    (int(op == Operation.ADD and cmd.side),1),
                    (cmd.price if op in (Operation.ADD,Operation.REPLACE) else 0,self.price_width),
                    (cmd.quantity if op in (Operation.ADD,Operation.REPLACE,Operation.EXECUTE,
                                            Operation.CANCEL) else 0,self.market.quantity_width))

    def decode_delta(self, word, bank, sequence):
        op, seq, oid, new, side, price, qty = unpack(
            word, (4,self.market.sequence_width,self.id_width,self.id_width,
                   1,self.price_width,self.market.quantity_width))
        cmd = Command(bank,op,seq,oid,new,bool(side),price,qty)
        if seq != sequence or self.delta(cmd,seq) != word:
            raise ValueError("delta has a discontinuous cursor or noncanonical fields")
        return cmd

    def rows(self, orders):
        result = []
        for index in range(self.market.slots):
            row = orders.get(index)
            result.append(0 if row is None else pack(
                (1,1),(row.side,1),(row.price,self.price_width),(row.size,self.market.quantity_width)
            ))
        return tuple(result)

    def materialize_rows(self, words):
        if len(words) != self.market.slots:
            raise ValueError("base image does not contain every order slot")
        book = MarketOrders(self.market)
        for index, value in enumerate(words):
            present, side, price, size = unpack(value,(1,1,self.price_width,self.market.quantity_width))
            if present:
                if price>=self.market.levels or not size:
                    raise ValueError("invalid live row")
                book.orders[index] = Order(bool(side),price,size)
            elif value:
                raise ValueError("invalid empty row padding")
        book.assert_invariants()
        return book


class Identity(NamedTuple):
    transfer: int
    bank: int
    run: int
    epoch: int
    generation: int


@dataclass(frozen=True)
class Frame:
    kind: int
    status: int
    identity: Identity
    sequence: int = 0
    index: int = 0
    row: int = 0
    delta: int = 0
    count: int = 0
    base_crc: int = 0
    tail_crc: int = 0
    cut_crc: int = 0

    @classmethod
    def terminal(cls, identity, g, rows, status, sequence=0, tail=(), final=()):
        return cls(DONE,status,identity,sequence=sequence,count=len(tail),
                   base_crc=canonical_crc(rows,g.row_width),
                   tail_crc=canonical_crc(tail,g.delta_width),
                   cut_crc=canonical_crc(final,g.row_width))


@dataclass(frozen=True)
class VerifiedCut:
    header: Frame
    done: Frame
    rows: tuple
    deltas: tuple
    final: tuple

    def json(self):
        return {"header":asdict(self.header),"done":asdict(self.done),"rows":self.rows,
                "deltas":self.deltas,"cut_rows":self.final}


class HandoverConsumer:
    """Treat all rows and deltas as provisional until the exact terminal proof."""

    def __init__(self, geometry):
        self.g = geometry
        self.reset()

    def reset(self):
        self.header = None
        self.rows = []
        self.tail = []

    def accept(self, frame):
        g = self.g
        if not 0<=frame.status<=CANCELLED:
            raise ValueError("unknown handover status")
        if frame.kind == HEADER:
            tag,bank,run,epoch,generation=frame.identity
            if (self.header or frame.status or not 0<=bank<g.market.banks or not 0<tag<1<<32 or
                not 0<run<1<<g.run or not 0<generation<1<<g.generation or
                not 0<=epoch<1<<g.market.epoch_width or not 0<=frame.sequence<=g.market.sequence_max or
                frame != Frame(HEADER,OK,frame.identity,sequence=frame.sequence)):
                raise ValueError("invalid or overlapping image header")
            self.header = frame
        elif self.header is None:
            if (frame.kind != DONE or frame.status == OK or
                frame != Frame(DONE,frame.status,frame.identity)):
                raise ValueError("successful image has no header")
        elif frame.identity != self.header.identity:
            raise ValueError("image identity changed midstream")
        elif frame.kind == ROW:
            if (self.tail or frame.index != len(self.rows) or frame.index >= g.market.slots or
                frame != Frame(ROW,OK,frame.identity,index=frame.index,row=frame.row)):
                raise ValueError("base row position is invalid")
            self.rows.append(frame.row)
        elif frame.kind == DELTA:
            if (len(self.rows) != g.market.slots or len(self.tail)>=g.tail or
                frame != Frame(DELTA,OK,frame.identity,delta=frame.delta)):
                raise ValueError("delta is before the base boundary or exceeds capacity")
            self.tail.append(frame.delta)
        elif frame.kind == DONE:
            return self.finish(frame)
        else:
            raise ValueError("unknown frame kind")
        return None

    def finish(self, done):
        g = self.g
        if done.status != OK:
            if (self.tail or len(self.rows) != g.market.slots or
                done != Frame.terminal(done.identity,g,self.rows,done.status)):
                raise ValueError("failed export has an invalid base or claims a replayable cut")
            self.reset()
            return None
        if done.count != len(self.tail):
            raise ValueError("terminal delta count disagrees")
        book = g.materialize_rows(self.rows)
        cursor = self.header.sequence
        for value in self.tail:
            cmd = g.decode_delta(value,self.header.identity.bank,cursor)
            if cmd.op != Operation.HEARTBEAT:
                if cmd.order_id>=g.market.slots or book.check(cmd)!=Status.OK:
                    raise ValueError("tail cannot be applied to the captured base")
                book.mutate(cmd)
                book.assert_invariants()
            cursor = (cursor+1) & g.market.sequence_max
        final = g.rows(book.orders)
        trusted = Frame.terminal(done.identity,g,self.rows,OK,cursor,self.tail,final)
        if done != trusted:
            raise ValueError("base, tail or final native checksum/cursor disagrees")
        result = VerifiedCut(self.header,done,tuple(self.rows),tuple(self.tail),final)
        self.reset()
        return result
