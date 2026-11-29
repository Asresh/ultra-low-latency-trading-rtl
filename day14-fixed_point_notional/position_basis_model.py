"""Independent position and checkpoint arithmetic using exact Fractions."""

from dataclasses import dataclass, replace
from fractions import Fraction

from notional_model import Request as NativeRequest, calculate

OPEN, FILL, MARK, READ, SEAL, RESTORE = range(6)
OK, BAD_SLOT, BAD_OP, BAD_FIELDS, EPOCH, INACTIVE, BUSY, SEQUENCE, EXHAUSTED, \
    BAD_CHECKPOINT, POSITION_RANGE, PNL_RANGE, UPSTREAM = range(13)


def word(*fields):
    value = 0
    for data, width in fields:
        if not -(1 << (width-1)) <= int(data) < 1 << width:
            raise ValueError(f"{data} does not fit in a {width}-bit field")
        value = (value << width) | (int(data) & ((1 << width)-1))
    return value


@dataclass(frozen=True)
class Geometry:
    books: int
    price: int
    qty: int
    pos: int
    pnl: int
    epoch: int
    seq: int
    tag: int
    bridge: int = 0
    fraction: int = 8

    @property
    def key(self):
        return self.books.bit_length()

    @property
    def basis(self):
        return self.price + self.pos

    @property
    def state(self):
        return 1 + 3*self.pos + 2*self.basis + 2*self.pnl

    @property
    def max_pos(self):
        return (1 << self.pos)-1

    @property
    def max_price(self):
        return (1 << self.price)-1

    @property
    def max_seq(self):
        return (1 << self.seq)-1

    def money_fits(self, *values):
        limit = 1 << (self.pnl-1)
        return all(-limit <= data < limit for data in values)

    def parameters(self):
        return dict(BOOKS=self.books, PRICE_W=self.price, QTY_W=self.qty, POS_W=self.pos,
                    PNL_W=self.pnl, EPOCH_W=self.epoch, SEQ_W=self.seq, TAG_W=self.tag,
                    USE_LINK=self.bridge, PRICE_FRAC=self.fraction)


GEOMETRIES = {
    "main": Geometry(3, 9, 6, 6, 17, 5, 7, 11),
    "tiny": Geometry(1, 2, 1, 2, 4, 4, 5, 8),
    "extreme": Geometry(2, 32, 32, 32, 66, 5, 6, 12),
    "linked": Geometry(3, 32, 32, 32, 68, 5, 7, 16, 1),
}


@dataclass(frozen=True)
class Basis:
    short: bool = False
    held: int = 0
    cost: int = 0
    origin_qty: int = 0
    origin_cost: int = 0
    residue: int = 0
    realized: int = 0
    fees: int = 0

    @property
    def net(self):
        return self.realized - self.fees

    def wire(self, g):
        return word((self.short, 1), (self.held, g.pos), (self.cost, g.basis),
                    (self.origin_qty, g.pos), (self.origin_cost, g.basis),
                    (self.residue, g.pos), (self.realized, g.pnl), (self.fees, g.pnl))

    def valid(self, g):
        if not g.money_fits(self.net):
            return False
        if not self.held:
            return self == Basis(realized=self.realized, fees=self.fees)
        if not (self.held <= self.origin_qty and self.held <= self.cost <= self.held*g.max_price
                and self.origin_qty <= self.origin_cost <= self.origin_qty*g.max_price):
            return False
        disposed = self.origin_qty - self.held
        allocation = Fraction(disposed*self.origin_cost, self.origin_qty)
        whole = allocation.numerator // allocation.denominator
        return (self.origin_cost-self.cost == whole and
                self.residue == (allocation-whole)*self.origin_qty)

    def gain(self, value, basis):
        return basis-value if self.short else value-basis

    def transact(self, g, sell, qty, price, fee):
        closed = min(qty, self.held) if self.held and sell != self.short else 0
        opened = qty - closed
        remaining = self.held - closed + opened
        if remaining > g.max_pos:
            return POSITION_RANGE, self, (0, 0, 0)
        allocated = residue = 0
        if closed:
            per_share = Fraction(self.origin_cost, self.origin_qty)
            old_allocated = int(per_share * (self.origin_qty-self.held))
            new_allocated = per_share * (self.origin_qty-self.held+closed)
            allocated = int(new_allocated)-old_allocated
            residue = int((new_allocated-int(new_allocated))*self.origin_qty)
        growth = opened*price
        delta = self.gain(closed*price, allocated)
        money = dict(realized=self.realized+delta, fees=self.fees+fee)
        if not g.money_fits(money["realized"], money["fees"], money["realized"]-money["fees"]):
            return PNL_RANGE, self, (0, 0, 0)
        cost = self.cost-allocated+growth
        if not remaining:
            after = Basis(**money)
        elif opened:
            after = Basis(sell, remaining, cost, remaining, cost, 0, **money)
        else:
            after = replace(self, held=remaining, cost=cost, residue=residue, **money)
        assert after.valid(g), after
        assert self.cost + growth == after.cost + allocated
        return OK, after, (allocated, growth, delta)


@dataclass(frozen=True)
class Command:
    op: int
    book: int
    epoch: int
    seq: int
    tag: int
    price: int = 0
    qty: int = 0
    sell: bool = False
    fee: int = 0
    source: int = 0
    bps: int = 0
    round_mode: int = 0
    limit_en: int = 0
    limit: int = 0
    seed: Basis = Basis()
    corrupt: bool = False

    def wire(self, g):
        return word((self.op, 3), (self.book, g.key), (self.epoch, g.epoch),
                    (self.seq, g.seq), (self.tag, g.tag), (self.price, g.price),
                    (self.qty, g.qty), (self.sell, 1), (self.fee, g.pnl), (self.source, 3),
                    (self.bps, 16), (self.round_mode, 2), (self.limit_en, 1), (self.limit, 64),
                    (self.seed.wire(g), g.state))

    def native(self, g):
        if not g.bridge:
            return self.source, self.fee
        if self.op != FILL:
            return (7 if any((self.bps, self.round_mode, self.limit_en, self.limit)) else 0), 0
        prior = calculate(NativeRequest(self.tag, self.price, self.qty, self.bps, self.round_mode,
                                        self.sell, self.limit if self.limit_en else None), g.fraction)
        if self.corrupt:
            return 7, 0
        scaled = prior.fee << g.fraction
        return int(prior.status) or (0 if g.money_fits(scaled) else 7), scaled


@dataclass
class Book:
    epoch: int = 0
    seq: int = 0
    active: bool = False
    exhausted: bool = False
    state: Basis = Basis()


class Ledger:
    def __init__(self, g):
        self.g = g
        self.reset()

    def reset(self):
        self.books = [Book() for _ in range(self.g.books)]

    def result(self, request):
        g, cmd = self.g, request
        source, fee = cmd.native(g)
        entry = cmd.op in (OPEN, RESTORE)
        known = cmd.book < len(self.books)
        book = self.books[cmd.book] if known else Book()
        read_only = cmd.op in (READ, MARK)
        fill = cmd.op == FILL
        status = OK
        released = opened = delta = mark = 0
        if not known:
            status = BAD_SLOT
        elif cmd.op > RESTORE:
            status = BAD_OP
        elif fill and source:
            status = UPSTREAM
        elif ((cmd.op != RESTORE and cmd.seed != Basis()) or
              (not fill and (cmd.sell or cmd.qty or fee or source)) or
              (not fill and cmd.op != MARK and cmd.price) or
              (read_only and cmd.seq) or (fill and not (cmd.price and cmd.qty))):
            status = BAD_FIELDS
        elif entry:
            if book.active:
                status = BUSY
            elif cmd.epoch <= book.epoch:
                status = EPOCH
            elif cmd.op == RESTORE and not cmd.seed.valid(g):
                status = BAD_CHECKPOINT
        elif not cmd.epoch or cmd.epoch != book.epoch:
            status = EPOCH
        elif not read_only:
            if not book.active:
                status = INACTIVE
            elif fill and book.exhausted:
                status = EXHAUSTED
            elif cmd.seq != book.seq:
                status = SEQUENCE
        if status == OK:
            if entry:
                book.state = cmd.seed if cmd.op == RESTORE else Basis()
                book.active, book.exhausted = True, False
                book.epoch, book.seq = cmd.epoch, cmd.seq
            elif cmd.op == SEAL:
                book.active = False
            elif fill:
                status, after, (released, opened, delta) = book.state.transact(
                    g, cmd.sell, cmd.qty, cmd.price, fee)
                if status == OK:
                    book.state = after
                    book.exhausted = book.seq == g.max_seq
                    book.seq += not book.exhausted
            elif cmd.op == MARK:
                mark = book.state.gain(cmd.price*book.state.held, book.state.cost)
        pack = word((cmd.op, 3), (source, 3), (status, 4), (cmd.book, g.key),
                    (book.epoch, g.epoch), (book.seq, g.seq), (cmd.tag, g.tag),
                    (book.active, 1), (book.exhausted, 1), (book.state.wire(g), g.state),
                    (released, g.basis), (opened, g.basis), (delta, g.basis+1),
                    (mark, g.basis+1), (book.state.net, g.pnl))
        return pack, status, released, delta, mark
