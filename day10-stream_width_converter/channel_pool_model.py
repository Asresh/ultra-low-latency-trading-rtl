"""Independent byte-list model of quota-protected framing and arbitration."""

from collections import deque
from dataclasses import dataclass
from enum import IntEnum


class Verdict(IntEnum):
    OK = 0
    KEEP = 1
    TAG = 2
    LENGTH = 3
    FIRST = 4
    ABORT = 5


@dataclass(frozen=True)
class Geometry:
    flows: int
    slots: int
    ingress: int
    egress: int
    capacity: int

    @property
    def fw(self):
        return self.flows.bit_length()

    @property
    def qw(self):
        return self.slots.bit_length()


def word(*fields):
    out = 0
    for value,width in fields:
        assert 0 <= value < 1 << width
        out = (out << width) | int(value)
    return out


@dataclass(frozen=True)
class Beat:
    data: bytes
    tag: int
    keep: int
    first: bool
    last: bool

    def wire(self, width):
        return word((int.from_bytes(self.data,"little"),8*width),(self.keep,width),
                    (self.first,1),(self.last,1),(self.tag,16))


@dataclass(frozen=True)
class Config:
    flow: int
    guarantee: int
    limit: int

    def wire(self, g):
        return word((self.flow,g.fw),(self.guarantee,g.qw),(self.limit,g.qw))


@dataclass
class Assembly:
    tag: int
    payload: bytearray
    length: int
    error: Verdict


@dataclass(frozen=True)
class Frame:
    tag: int
    payload: bytes


class Pool:
    def __init__(self, geometry):
        self.g = geometry
        self.reset()

    def reset(self):
        g = self.g
        self.guarantees = [int(g.slots>=g.flows)] * g.flows
        self.limits = [g.slots] * g.flows
        self.assemblies = [None] * g.flows
        self.queues = [deque() for _ in range(g.flows)]
        self.reports = [None] * g.flows
        self.config_reply = None
        self.ingress_cursor = self.egress_cursor = 0
        self.egress = None
        self.out_bytes = 0

    def owner_count(self, flow):
        assembly = self.assemblies[flow]
        return len(self.queues[flow]) + int(assembly is not None and assembly.error==Verdict.OK)

    def pick(self, cursor, candidates):
        return next((flow for step in range(self.g.flows)
                    if (flow := (cursor+step) % self.g.flows) in candidates),None)

    def check_config(self, cfg, owned, free):
        if cfg.flow>=self.g.flows:
            return 1
        if not cfg.guarantee<=cfg.limit<=self.g.slots:
            return 2
        if owned[cfg.flow]>cfg.limit:
            return 3
        guarantees = list(self.guarantees)
        guarantees[cfg.flow]=cfg.guarantee
        if sum(guarantees)>self.g.slots or sum(max(g-o,0) for g,o in zip(guarantees,owned))>free:
            return 4
        return 0

    def classify(self, flow, beat):
        old = self.assemblies[flow]
        if old is not None and old.error!=Verdict.OK:
            return old.error
        lanes = [i for i in range(self.g.ingress) if beat.keep & (1<<i)]
        if not lanes or lanes!=list(range(len(lanes))) or (not beat.last and len(lanes)!=self.g.ingress):
            return Verdict.KEEP
        if beat.first!=(old is None):
            return Verdict.FIRST
        if old is not None and beat.tag!=old.tag:
            return Verdict.TAG
        if (0 if old is None else old.length)+len(lanes)>self.g.capacity:
            return Verdict.LENGTH
        return Verdict.OK

    def update_input(self, flow, beat, code):
        old = self.assemblies[flow]
        if old is None:
            old = Assembly(beat.tag,bytearray(),0,Verdict.OK)
        selected = bytes(value for index,value in enumerate(beat.data) if beat.keep & (1<<index))
        old.length+=len(selected)
        old.error=code
        if code==Verdict.OK:
            old.payload.extend(selected)
        else:
            old.payload.clear()
        if beat.last:
            if code==Verdict.OK:
                self.queues[flow].append(Frame(old.tag,bytes(old.payload)))
            self.reports[flow]=(old.tag,min(old.length,65535),code)
            self.assemblies[flow]=None
        else:
            self.assemblies[flow]=old

    def cycle(self, reset, beats, aborts, m_ready, report_ready, cfg, cfg_reply_ready):
        g = self.g
        if reset:
            self.reset()
            return (0,0,0,0,0,0,0,0,0,0,g.slots),{}
        owned = [self.owner_count(i) for i in range(g.flows)]
        free = g.slots-sum(owned)
        reserve = sum(max(r-o,0) for r,o in zip(self.guarantees,owned))
        cfg_ready = self.config_reply is None or cfg_reply_ready
        config_code = self.check_config(cfg,owned,free) if cfg is not None and cfg_ready else None
        do_config = config_code==0
        ready_aborts = {flow for flow,a in enumerate(self.assemblies) if a is not None}
        aborted = {flow for flow in ready_aborts if aborts & (1<<flow)}
        pending = {flow for flow,r in enumerate(self.reports) if r is not None}
        potential = {}
        for flow,beat in enumerate(beats):
            if beat is None or flow in aborted:
                continue
            error = self.classify(flow,beat)
            can_start = (not do_config and owned[flow]<self.limits[flow] and free>0 and
                         (owned[flow]<self.guarantees[flow] or free>reserve))
            mailbox = flow not in pending or report_ready & (1<<flow)
            if flow in ready_aborts or (mailbox and (error!=Verdict.OK or can_start)):
                potential[flow]=error
        writer = self.pick(self.ingress_cursor,potential)

        reader = self.egress if self.egress is not None else self.pick(
            self.egress_cursor,{flow for flow,q in enumerate(self.queues) if q})
        rv = self.config_reply
        piece, finishing = 0,False
        if reader is not None:
            frame = self.queues[reader][0]
            selected = frame.payload[self.out_bytes:self.out_bytes+g.egress]
            finishing = len(frame.payload)==self.out_bytes+len(selected)
            piece = word((int.from_bytes(selected,"little"),8*g.egress),
                         ((1<<len(selected))-1,g.egress),(self.out_bytes==0,1),(finishing,1),
                         (reader,g.fw),(frame.tag,16))
        reports = sum(word((r[0],16),(r[1],16),(r[2],3)) << (35*flow)
                      for flow,r in enumerate(self.reports) if r is not None)
        sampled=(0 if writer is None else 1<<writer,sum(1<<f for f in ready_aborts),
                 int(reader is not None),piece,sum(1<<f for f in pending),reports,
                 int(cfg_ready),int(rv is not None),rv or 0,
                 sum(count << (g.qw*flow) for flow,count in enumerate(owned)),free)

        if cfg_ready:
            self.config_reply=None
        if config_code is not None:
            if do_config:
                self.guarantees[cfg.flow]=cfg.guarantee
                self.limits[cfg.flow]=cfg.limit
            reserve, limit = (0,0) if cfg.flow>=g.flows else (self.guarantees[cfg.flow],self.limits[cfg.flow])
            self.config_reply=word((config_code,3),(cfg.flow,g.fw),(reserve,g.qw),(limit,g.qw))

        for flow in range(g.flows):
            if report_ready & (1<<flow):
                self.reports[flow]=None
        for flow in aborted:
            a = self.assemblies[flow]
            self.reports[flow]=(a.tag,min(a.length,65535),Verdict.ABORT if a.error==Verdict.OK else a.error)
            self.assemblies[flow]=None
        if reader is not None:
            if m_ready and finishing:
                self.queues[reader].popleft()
                self.egress_cursor=(reader+1) % g.flows
                self.egress,self.out_bytes=None,0
            else:
                self.egress=reader
                if m_ready:
                    self.out_bytes+=g.egress
        incoming = None if writer is None else beats[writer]
        if incoming is not None:
            self.update_input(writer,incoming,potential[writer])
            self.ingress_cursor=(writer+1) % g.flows
        return sampled,{"in":int(writer is not None),"out":int(reader is not None and m_ready),
                        "frames":int(reader is not None and m_ready and finishing),"aborted":len(aborted),
                        "cfg":config_code,"verdict":potential[writer] if incoming is not None and incoming.last else None,
                        "report_stalls":sum(not report_ready & (1<<flow) for flow in pending),
                        "capacity_stalls":sum(beat is not None and flow not in potential for flow,beat in enumerate(beats))}
