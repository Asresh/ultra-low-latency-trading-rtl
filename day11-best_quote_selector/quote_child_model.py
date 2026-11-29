"""Cycle reference for per-venue handoff and parent settlement."""

from __future__ import annotations

from dataclasses import dataclass, field
from enum import IntEnum


class Phase(IntEnum):
    ABSENT = 0
    QUEUED = 1
    SENT = 2
    UNCERTAIN = 3
    FINAL = 4
    NEVER_SENT = 5
    EXPIRED = 6


class Operation(IntEnum):
    UPDATE = 0
    CLOSE = 1
    NO_WIRE = 2
    UNKNOWN = 3


def pack(*fields):
    out = 0
    for value, width in fields:
        assert 0 <= value < 1 << width, (value,width)
        out = out << width | int(value)
    return out


@dataclass(frozen=True)
class Geometry:
    venues: int = 3
    bundles: int = 3
    instruments: int = 2
    slots: int = 3
    token_w: int = 5
    run_w: int = 8
    proof_w: int = 5
    tag_w: int = 8
    price_w: int = 10
    qty_w: int = 6
    fee_w: int = 4
    seq_w: int = 5
    time_w: int = 7

    @property
    def child_w(self):
        return self.venues.bit_length()+self.price_w+self.qty_w+self.fee_w+self.seq_w+self.time_w

    @property
    def total_w(self):
        return self.qty_w+(self.venues-1).bit_length()

    @property
    def tx_w(self):
        return self.run_w+self.slots.bit_length()+self.token_w+self.tag_w+self.instruments.bit_length()+1+self.child_w

    def expired(self, now, then, limit):
        return (now-then) % (1 << self.time_w) >= limit


@dataclass(frozen=True)
class Child:
    venue: int
    quantity: int
    price: int = 100
    fee: int = 0
    sequence: int = 0
    age: int = 0

    def wire(self, g):
        return pack((self.venue,g.venues.bit_length()),(self.price,g.price_w),(self.quantity,g.qty_w),
                    (self.fee,g.fee_w),(self.sequence,g.seq_w),(self.age,g.time_w))


@dataclass(frozen=True)
class Grant:
    tag: int
    slot: int
    generation: int
    instrument: int
    buy: int
    send: int
    proof: int
    children: tuple[Child | None, ...]
    qualified: bool = True

    def wire(self, g):
        children = sum(child.wire(g) << (i*g.child_w)
                       for i,child in enumerate(self.children) if child is not None)
        return pack((self.qualified,1),(self.slot,g.slots.bit_length()),(self.generation,g.token_w),
                    (self.tag,g.tag_w),(self.instrument,g.instruments.bit_length()),(self.buy,1),
                    (self.send,g.time_w),(self.proof,g.time_w),(children,g.venues*g.child_w))

    def identity(self, g, run):
        return ((run,g.run_w),(self.slot,g.slots.bit_length()),(self.generation,g.token_w),
                (self.tag,g.tag_w),(self.instrument,g.instruments.bit_length()),(self.buy,1))


@dataclass(frozen=True)
class Proof:
    run: int
    slot: int
    generation: int
    venue: int
    serial: int
    op: Operation
    filled: int

    def wire(self, g):
        return pack((self.run,g.run_w),(self.slot,g.slots.bit_length()),(self.generation,g.token_w),
                    (self.venue,g.venues.bit_length()),(self.serial,g.proof_w),
                    (self.op,2),(self.filled,g.qty_w))


@dataclass
class Ticket:
    child: Child
    phase: Phase = Phase.QUEUED
    started: int = 0
    filled: int = 0
    proof: Proof | None = None
    ambiguous: bool = False


@dataclass
class Bundle:
    grant: Grant
    tick: int
    children: dict[int,Ticket] = field(init=False)
    reported: bool = False

    def __post_init__(self):
        self.children = {child.venue:Ticket(child) for child in self.grant.children}


class Coordinator:
    def __init__(self, geography):
        self.g = geography
        self.reset(0)

    def reset(self, run):
        self.run = run
        self.rows = [None] * self.g.bundles
        self.seen = [0] * self.g.slots
        self.tx_next = [0] * self.g.venues
        self.tx_offer = [None] * self.g.venues
        self.parent_next = 0
        self.parent_offer = None
        self.faults = set()
        self.receipt = None

    def choose(self, cursor, allowed):
        return next((index for step in range(self.g.bundles)
                     if (index := (cursor+step) % self.g.bundles) in allowed),None)

    def accept_status(self, grant):
        g = self.g
        if grant is None or not grant.qualified:
            return 1
        seen = set()
        hole = False
        for child in grant.children:
            if child is None:
                hole = True
                continue
            if hole or child.venue in seen or child.venue >= g.venues or child.quantity == 0:
                return 2
            seen.add(child.venue)
        if (grant.slot >= g.slots or grant.generation == 0 or grant.instrument >= g.instruments or not seen or
            not 0 < min(grant.send,grant.proof) <= max(grant.send,grant.proof) < 1 << (g.time_w-1)):
            return 2
        return 3 if grant.generation <= self.seen[grant.slot] else 0

    def check_proof(self, proof):
        if (not self.run or proof.run != self.run or proof.slot >= self.g.slots or
                proof.venue >= self.g.venues or not proof.generation or not proof.serial):
            return 1,None
        row = next((index for index,bundle in enumerate(self.rows) if bundle is not None and
                    (bundle.grant.slot,bundle.grant.generation)==(proof.slot,proof.generation)),None)
        ticket = None if row is None else self.rows[row].children.get(proof.venue)
        if ticket is None or ticket.phase==Phase.EXPIRED or (ticket.proof and proof.serial<ticket.proof.serial):
            return 2,None
        if ticket.phase==Phase.QUEUED:
            return 3,None
        if ticket.proof and (proof.serial == ticket.proof.serial or ticket.phase in (Phase.FINAL,Phase.NEVER_SENT)):
            same = (proof.op,proof.filled)==(ticket.proof.op,ticket.filled)
            return (5 if same else 6),None
        if not ticket.filled <= proof.filled <= ticket.child.quantity or (proof.op==Operation.NO_WIRE and proof.filled):
            return 4,None
        return 0,(row,proof.venue)

    def summary(self, bundle):
        g = self.g
        totals = [0]*5
        states = amounts = ambiguous = 0
        for venue,ticket in bundle.children.items():
            quantity = ticket.child.quantity
            totals[0] += quantity
            totals[1] += quantity if ticket.phase in (Phase.FINAL,Phase.NEVER_SENT) else 0
            totals[2] += ticket.filled
            totals[3] += quantity if ticket.phase==Phase.EXPIRED else 0
            totals[4] += quantity if ticket.phase==Phase.NEVER_SENT else 0
            states |= ticket.phase << (3*venue)
            amounts |= ticket.filled << (g.qty_w*venue)
            ambiguous |= int(ticket.ambiguous) << venue
        return pack(*bundle.grant.identity(g,self.run),*((value,g.total_w) for value in totals),
                    (ambiguous,g.venues),(states,3*g.venues),(amounts,g.venues*g.qty_w))

    def cycle(self, reset, run, now, grant, ready_mask, proof, ack_ready, parent_ready):
        g = self.g
        if reset:
            self.reset(run)
            return (0,self.accept_status(grant),0,0,0,0,0,0,0,0,0,0),{}
        free = next((i for i,b in enumerate(self.rows) if b is None),None)
        status = self.accept_status(grant)
        in_ready = status==1 or bool(self.run and status==0 and free is not None)
        proof_ready = self.receipt is None or ack_ready
        code, target = self.check_proof(proof) if proof is not None and proof_ready else (None,None)

        fenced = set(self.faults)
        if code == 6:
            fenced.add(proof.venue)
        uncertain, expiring, timeout, complete, queued = set(),set(),set(),set(),[set() for _ in range(g.venues)]
        for index,bundle in enumerate(self.rows):
            if bundle is None:
                continue
            if not bundle.reported and all(t.phase >= Phase.FINAL for t in bundle.children.values()):
                complete.add(index)
            for venue,ticket in bundle.children.items():
                key = index,venue
                resolved = target==key and proof.op in (Operation.CLOSE,Operation.NO_WIRE)
                if ticket.phase==Phase.UNCERTAIN:
                    uncertain.add(venue)
                    if not resolved:
                        fenced.add(venue)
                if ticket.phase==Phase.SENT and g.expired(now,ticket.started,bundle.grant.proof) and not resolved:
                    timeout.add(key)
                    fenced.add(venue)
                if target==key and proof.op==Operation.UNKNOWN:
                    fenced.add(venue)
                if ticket.phase==Phase.QUEUED:
                    if g.expired(now,bundle.tick,bundle.grant.send):
                        expiring.add(key)
                    else:
                        queued[venue].add(index)

        issued = set()
        tx_valid = tx_use = payload = 0
        holds = set(self.tx_offer) - {None}
        for venue in range(g.venues):
            candidates = () if venue in fenced else queued[venue]
            held = self.tx_offer[venue]
            choice = held if held is not None else self.choose(self.tx_next[venue],candidates)
            if choice is None:
                continue
            tx_valid |= 1 << venue
            bundle = self.rows[choice]
            ticket = bundle.children[venue]
            payload |= pack(*bundle.grant.identity(g,self.run),(ticket.child.wire(g),g.child_w)) << (venue*g.tx_w)
            applicable = choice in candidates
            tx_use |= int(applicable) << venue
            if held is None:
                self.tx_next[venue] = (choice+1) % g.bundles
            if ready_mask & (1 << venue):
                self.tx_offer[venue] = None
                if applicable:
                    issued.add((choice,venue))
            else:
                self.tx_offer[venue] = choice

        parent = self.parent_offer if self.parent_offer is not None else self.choose(self.parent_next,complete)
        output = (int(in_ready),status,tx_valid,tx_use,payload,int(proof_ready),
                  int(self.receipt is not None),self.receipt or 0,int(parent is not None),
                  0 if parent is None else self.summary(self.rows[parent]),
                  sum(1 << v for v in uncertain),sum(1 << v for v in self.faults))

        for index,bundle in enumerate(self.rows):
            if bundle is not None and bundle.reported and index not in holds:
                self.rows[index]=None
        if parent is not None:
            if parent_ready:
                self.rows[parent].reported=True
                self.parent_offer=None
                self.parent_next=(parent+1) % g.bundles
            else:
                self.parent_offer=parent
        if proof_ready:
            self.receipt=None
        if proof_ready and proof is not None:
            self.receipt=code << (g.run_w+g.slots.bit_length()+g.token_w+g.venues.bit_length()+
                                  g.proof_w+2+g.qty_w) | proof.wire(g)
            if code==6:
                self.faults.add(proof.venue)
        for index,venue in issued:
            ticket=self.rows[index].children[venue]
            ticket.phase,ticket.started=Phase.SENT,now
        for index,venue in expiring:
            self.rows[index].children[venue].phase=Phase.EXPIRED
        if target is not None:
            index,venue=target
            ticket=self.rows[index].children[venue]
            ticket.filled,ticket.proof=proof.filled,proof
            if proof.op==Operation.CLOSE:
                ticket.phase=Phase.FINAL
            elif proof.op==Operation.NO_WIRE:
                ticket.phase=Phase.NEVER_SENT
            elif proof.op==Operation.UNKNOWN:
                timeout.add(target)
        for index,venue in timeout:
            ticket=self.rows[index].children[venue]
            ticket.phase,ticket.ambiguous=Phase.UNCERTAIN,True
        if grant and in_ready and status==0:
            self.rows[free]=Bundle(grant,now)
            self.seen[grant.slot]=grant.generation
        return output,{"sent":len(issued),"expired":len(expiring),"uncertain":len(timeout),
                       "retired":int(parent is not None and parent_ready),
                       "evidence":code,"admit":status if grant and in_ready else None,
                       "blocked":status if grant and not in_ready else None}
