"""Independent compressed-round class scheduler with native lease accounting."""

from collections import deque
from dataclasses import dataclass

from vector_credit_model import Ledger, Reservation


def pack(*fields):
    result=0
    for value,width in fields:
        assert 0<=value<1<<width, (value,width)
        result=(result<<width)|int(value)
    return result


def lanes(values,width):
    return sum(value << (width*lane) for lane,value in enumerate(values))


@dataclass(frozen=True)
class Geometry:
    lanes: int=3
    depth: int=3
    slots: int=4
    dw: int=4
    bw: int=8
    gw: int=5
    rw: int=5
    payload_w: int=24
    desc_work: int=3
    port: tuple=(9,23)
    local: tuple=(5,18)

    @property
    def balance_w(self):
        return max(self.dw+self.desc_work.bit_length(),self.bw)+2

    @property
    def quanta(self):
        return [(5,10,7,3)[lane%4] for lane in range(self.lanes)]


@dataclass(frozen=True)
class Order:
    descriptors: int
    size: int
    tag: int
    payload: int

    def wire(self,g):
        return pack((self.descriptors,g.dw),(self.size,g.bw),(self.tag,16),(self.payload,g.payload_w))


def return_wire(p,g):
    return pack((p.slot,g.slots.bit_length()),(p.run,g.rw),(p.generation,g.gw),(p.mask,2),
                (p.descriptors,g.dw),(p.size,g.bw),(p.tag,16))


def grant_wire(grant,g):
    if grant is None:
        return 0
    p,status,gen,blocked=grant
    return pack((status,3),(p.slot,g.slots.bit_length()),(p.lane,g.lanes.bit_length()),
                (p.run,g.rw),(gen,g.gw),(p.descriptors,g.dw),(p.size,g.bw),
                (p.tag,16),(p.payload,g.payload_w),(blocked,4))


def ack_wire(ack,g):
    if ack is None:
        return 0
    update,status,d,b,closed=ack
    return pack((status,3),(update.slot,g.slots.bit_length()),(update.run,g.rw),(update.generation,g.gw),
                (update.tag,16),(d,g.dw),(b,g.bw),(closed,1))


class Scheduler:
    def __init__(self,g):
        self.g=g
        self.ledger=Ledger(g.lanes,g.slots,(1<<g.gw)-1,g.port,g.local)
        self.reset(0)

    def reset(self,run):
        self.run=run
        self.ledger.reset()
        self.orders=[deque() for _ in range(self.g.lanes)]
        self.deficits=[0]*self.g.lanes
        self.lane_cursor=self.slot_cursor=0
        self.grant=self.ack=None

    def choose(self,limit,start,allowed):
        return next((index for offset in range(limit)
                     if (index:=(start+offset)%limit) in allowed),None)

    def cycle(self,reset,run,offers,grant_ready,ret,ack_ready):
        g=self.g
        if reset:
            self.reset(run)
            return (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0),{}
        grant=self.grant
        ack=self.ack
        can_admit=grant is None or grant_ready
        can_return=ack is None or ack_ready
        used=self.ledger.used()
        lane_used=[self.ledger.used(lane) for lane in range(g.lanes)]
        occupied=sum(1<<n for n in self.ledger.live)
        exhausted=sum(1<<n for n,generation in enumerate(self.ledger.generations)
                      if generation==self.ledger.generation_max)

        # The same-edge transfer publishes its lease before a cumulative
        # completion is checked. Feasibility sees the post-return ledger.
        if grant is not None and grant_ready:
            self.ledger.publish(*grant)
        if can_return:
            self.ack=self.ledger.progress(ret) if ret is not None else None
        available=set(range(g.slots))-set(self.ledger.live)-{
            index for index,generation in enumerate(self.ledger.generations)
            if generation==self.ledger.generation_max}
        allocation=self.choose(g.slots,self.slot_cursor,available)
        candidates={}
        if allocation is not None:
            free_port=tuple(cap-use for cap,use in zip(g.port,self.ledger.used()))
            for lane,queue in enumerate(self.orders):
                if not queue:
                    continue
                order=queue[0]
                free_lane=tuple(cap-use for cap,use in zip(g.local,self.ledger.used(lane)))
                if (order.descriptors<=min(free_port[0],free_lane[0])
                    and order.size<=min(free_port[1],free_lane[1])):
                    candidates[lane]=order.size+g.desc_work*order.descriptors

        # Deliberately evaluate successive DRR rounds. The RTL jumps to
        # the first useful round using a ceiling division.
        working=list(self.deficits)
        rounds=0
        chosen=None
        if can_admit and candidates:
            funded=lambda: {lane for lane,charge in candidates.items() if charge<=working[lane]}
            while not funded():
                for lane in candidates:
                    working[lane]+=g.quanta[lane]
                rounds+=1
            chosen=self.choose(g.lanes,self.lane_cursor,funded())

        allowed,invalid=0,0
        for lane,order in enumerate(offers):
            legitimate=bool(order and self.run and 0<order.descriptors<=min(g.port[0],g.local[0])
                            and 0<order.size<=min(g.port[1],g.local[1]))
            if not legitimate or len(self.orders[lane])<g.depth or chosen==lane:
                allowed|=1<<lane
            if order is not None and not legitimate:
                invalid|=1<<lane
        cumulative=(
            allowed,invalid,int(grant is not None),grant_wire(grant,g),
            int(can_return),int(ack is not None),ack_wire(ack,g),*used,
            lanes((use[0] for use in lane_used),g.dw),lanes((use[1] for use in lane_used),g.bw),
            occupied,exhausted,lanes((len(q) for q in self.orders),g.depth.bit_length()),
            sum(1<<lane for lane in candidates),lanes(self.deficits,g.balance_w),rounds)
        if can_admit:
            self.grant=None
        if chosen is not None:
            p=self.orders[chosen].popleft()
            booking=Reservation(allocation,chosen,self.run,p.descriptors,p.size,p.tag,p.payload)
            self.grant=self.ledger.reserve(booking)
            assert self.grant[1]==0
            working[chosen]-=candidates[chosen]
            self.slot_cursor=(allocation+1)%g.slots
            self.lane_cursor=(chosen+1)%g.lanes
        for lane,order in enumerate(offers):
            if order is not None and allowed & ~invalid & (1<<lane):
                self.orders[lane].append(order)
        self.deficits=[working[lane] if self.orders[lane] else 0 for lane in range(g.lanes)]
        return cumulative,{"booked":int(chosen is not None), "rounds":rounds,
            "grants":int(grant is not None and grant_ready),
            "returns":int(ack is not None and ack_ready),
            "same_slot":int(chosen is not None and occupied & (1<<allocation)!=0),
            "skip_lane_zero":int(chosen is not None and chosen!=0 and bool(self.orders[0]) and 0 not in candidates)}
