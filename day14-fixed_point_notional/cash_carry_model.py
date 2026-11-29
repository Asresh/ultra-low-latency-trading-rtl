"""Unbounded cumulative cash oracle and controller for the streaming quantizer."""

from __future__ import annotations

from dataclasses import dataclass, replace
from enum import IntEnum
from fractions import Fraction


class Op(IntEnum):
    OPEN = 0
    POST = 1
    READ = 2
    SEAL = 3
    RESTORE = 4


class Status(IntEnum):
    OK = 0
    ACCOUNT = 1
    OP = 2
    FIELDS = 3
    EPOCH = 4
    INACTIVE = 5
    BUSY = 6
    SEQUENCE = 7
    EXHAUSTED = 8
    CHECKPOINT = 9


@dataclass(frozen=True)
class Geometry:
    accounts: int
    raw_width: int
    fraction: int
    epoch_width: int
    sequence_width: int
    tag_width: int = 12

    @property
    def account_width(self):
        return self.accounts.bit_length()

    @property
    def scale(self):
        return 1 << self.fraction

    @property
    def max_sequence(self):
        return (1 << self.sequence_width)-1

    @property
    def max_epoch(self):
        return (1 << self.epoch_width)-1

    @property
    def amount_limits(self):
        return -(1 << (self.raw_width-1)), (1 << (self.raw_width-1))-1

    @property
    def request_widths(self):
        return (3,self.account_width,self.epoch_width,self.sequence_width,self.tag_width,
                self.raw_width,self.fraction+1,1)

    @property
    def response_widths(self):
        return (3,4,self.account_width,self.tag_width,self.epoch_width,self.sequence_width,1,1,1,
                self.fraction+1,self.raw_width-self.fraction+1)


@dataclass(frozen=True)
class Account:
    epoch: int = 0
    next: int = 0
    active: bool = False
    exhausted: bool = False
    raw_total: int = 0
    paid: int = 0

    def remainder(self, scale):
        return self.raw_total-self.paid*scale

    def note(self, geometry):
        return self.epoch,self.next,self.active,self.exhausted,self.paid&1,self.remainder(geometry.scale)


@dataclass(frozen=True)
class Request:
    op: int
    account: int = 0
    epoch: int = 0
    sequence: int = 0
    tag: int = 0
    raw: int = 0
    seed_residual: int = 0
    seed_parity: bool = False

    def fields(self):
        return self.op,self.account,self.epoch,self.sequence,self.tag,self.raw,self.seed_residual,self.seed_parity


@dataclass(frozen=True)
class Reply:
    op: int
    status: int
    account: int
    tag: int
    state: Account
    delta: int = 0

    def fields(self, geometry):
        return (self.op,self.status,self.account,self.tag,*self.state.note(geometry),self.delta)


class Ledger:
    def __init__(self, geometry):
        self.geometry = geometry
        self.reset()

    def reset(self):
        self.accounts = [Account() for _ in range(self.geometry.accounts)]

    def feed(self, req):
        g = self.geometry
        known = 0 <= req.account < len(self.accounts)
        previous = self.accounts[req.account] if known else Account()
        status = Status.OK
        if not known:
            status = Status.ACCOUNT
        elif req.op not in tuple(Op):
            status = Status.OP
        elif ((req.op != Op.POST and req.raw != 0) or
              (req.op != Op.RESTORE and (req.seed_residual != 0 or req.seed_parity)) or
              (req.op == Op.READ and req.sequence != 0)):
            status = Status.FIELDS
        elif req.op in (Op.OPEN,Op.RESTORE):
            if previous.active:
                status = Status.BUSY
            elif req.epoch <= previous.epoch:
                status = Status.EPOCH
            elif req.op == Op.RESTORE and (
                abs(req.seed_residual)*2 > g.scale or (abs(req.seed_residual)*2 == g.scale and req.seed_parity)
            ):
                status = Status.CHECKPOINT
        elif req.epoch == 0 or req.epoch != previous.epoch:
            status = Status.EPOCH
        elif req.op != Op.READ:
            if not previous.active:
                status = Status.INACTIVE
            elif req.op == Op.POST and previous.exhausted:
                status = Status.EXHAUSTED
            elif req.sequence != previous.next:
                status = Status.SEQUENCE

        delta = 0
        state = previous
        if status == Status.OK:
            if req.op == Op.OPEN:
                state = Account(req.epoch,req.sequence,True)
            elif req.op == Op.RESTORE:
                # The nearest even operation is translationally invariant by
                # even units. Pick a representative with the exported parity.
                representative = int(req.seed_parity)
                state = Account(req.epoch,req.sequence,True,False,
                                representative*g.scale+req.seed_residual,representative)
            elif req.op == Op.SEAL:
                state = replace(previous,active=False)
            elif req.op == Op.POST:
                new_total = previous.raw_total+req.raw
                rounded = round(Fraction(new_total,g.scale))
                delta = rounded-previous.paid
                state = replace(previous,raw_total=new_total,paid=rounded,
                                exhausted=previous.next == g.max_sequence,
                                next=min(g.max_sequence,previous.next+1))
            self.accounts[req.account] = state
        return Reply(req.op,status,req.account,req.tag,state,delta)


def packed(fields, widths):
    if len(fields) != len(widths):
        raise ValueError("cash carry field count differs from its wire widths")
    out = 0
    for field,width in zip(fields,widths):
        if not -(1 << (width-1)) <= field < (1 << width):
            raise ValueError(f"field {field} does not fit in {width} bits")
        out = (out << width) | (field & ((1 << width)-1))
    return out
