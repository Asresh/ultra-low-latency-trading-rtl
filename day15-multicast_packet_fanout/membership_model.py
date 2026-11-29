"""Set-level membership transaction and cursor snapshot reference."""

from collections import deque
from dataclasses import dataclass

from repair_model import high, low
from replay_model import Configuration, Geometry, Input, Op, ReplayJournal


@dataclass(frozen=True)
class Profile:
    ports: int=3
    retain: int=4
    geometry: tuple=(3,2,8,4,8)
    version_w: int=4

    @property
    def journal(self):
        return Geometry(self.ports,self.retain,*self.geometry)


@dataclass(frozen=True)
class Change:
    epoch: int
    version: int
    mask: int
    enabled: int
    following: int
    starts: tuple
    tag: int


@dataclass(frozen=True)
class Snapshot:
    epoch: int
    version: int
    next: int
    earliest: int
    members: int
    versions: tuple
    cursors: tuple


class Membership:
    def __init__(self, profile):
        self.p = profile
        self.g = profile.journal
        self.journal = ReplayJournal(self.g)
        self.reset(0,0)

    def reset(self, epoch, seed):
        self.journal.reset(epoch,seed)
        self.version = 0
        self.enabled = 0
        self.port_versions = [0]*self.g.ports
        self.cursors = [0]*self.g.ports
        self.plan = None
        self.program = deque()
        self.phase = "idle"
        self.cutover = None
        self.result = self.snapshot = None

    def validate(self, change):
        if change.epoch != self.journal.epoch:
            return 2
        if change.version != self.version:
            return 3
        if not change.mask:
            return 1
        if change.enabled & ~change.mask or change.following & ~change.enabled:
            return 4
        seek = change.enabled & ~change.following
        if any(start and not seek & (1<<port) for port,start in enumerate(change.starts)):
            return 4
        if any(start > self.journal.next_sequence for start in change.starts):
            return 5
        if self.version == (1 << self.p.version_w)-1:
            return 6
        return 0

    def make_snapshot(self):
        return Snapshot(self.journal.epoch,self.version,self.journal.next_sequence,self.journal.earliest,
                        self.enabled,tuple(self.port_versions),tuple(self.cursors))

    def run(self, rst, epoch, seed, change, result_ready, checkpoint, snapshot_ready, beat, report_ready, m_ready):
        idle = self.phase == "idle"
        if rst:
            self.reset(epoch,seed)
            return (False,False,None,None,0,None,0,0,False,(),(),0,0,0), {}
        native_input = Input(beat=beat,ready=m_ready,report_ready=report_ready,
                             cfg_report_ready=self.phase=="ack")
        current = self.journal.sample(native_input)
        ready = idle and (self.result is None or result_ready)
        status = self.validate(change) if ready and change else None
        start = status == 0
        paused = self.plan.mask if not idle else change.mask if start else 0
        cp_ready = idle and not start and (self.snapshot is None or snapshot_ready)
        pins = (ready,cp_ready,self.result,self.snapshot,paused,current,self.version,self.enabled,
                not idle,tuple(self.port_versions),tuple(self.cursors),
                self.journal.epoch,self.journal.next_sequence,self.journal.earliest)

        if result_ready:
            self.result = None
        if snapshot_ready:
            self.snapshot = None
        if checkpoint and cp_ready:
            self.snapshot = self.make_snapshot()
        for port,event in enumerate(current.offered):
            if event and event.last and (1<<port) & m_ready:
                self.cursors[port] = event.resume if event.gap else event.sequence+1

        cfg = None
        published = False
        if start:
            self.plan = change
            self.phase = "drain"
        elif status is not None:
            self.result = (status,change.tag,self.version,change.mask,0)
        elif self.phase == "drain":
            if not any(event and self.plan.mask & (1<<port) for port,event in enumerate(current.offered)):
                self.cutover = self.journal.next_sequence
                for port,start in enumerate(self.plan.starts):
                    if self.plan.mask & (1<<port):
                        enabled = bool(self.plan.enabled & (1<<port))
                        actual = (self.cutover if self.plan.following & (1<<port) else start) if enabled else 0
                        self.program.append(Configuration(Op.REPLAY if enabled else Op.DETACH,port,
                                                          self.plan.epoch,actual))
                self.phase = "program"
        elif self.phase == "program" and current.cfg_ready:
            cfg = self.program[0]
            self.phase = "ack"
        elif self.phase == "ack" and current.cfg_report is not None:
            reply,expected = current.cfg_report,self.program.popleft()
            assert reply.status == 0 and reply.port == expected.port and reply.cursor == expected.sequence
            if self.program:
                self.phase = "program"
            else:
                self.version += 1
                self.enabled = (self.enabled & ~self.plan.mask) | self.plan.enabled
                for port,start in enumerate(self.plan.starts):
                    if self.plan.mask & (1<<port):
                        self.port_versions[port] = self.version
                        self.cursors[port] = (self.cutover if self.plan.following & (1<<port) else start)
                self.result = (0,self.plan.tag,self.version,self.plan.mask,self.cutover)
                self.plan = None
                self.phase = "idle"
                published = True

        self.journal.step(Input(config=cfg,beat=beat,ready=m_ready,report_ready=report_ready,
                                cfg_report_ready=native_input.cfg_report_ready,pause_ports=paused))
        notes = {"change":published,"checkpoint":bool(checkpoint and cp_ready),
                 "independent_delivery": bool(paused and any(
                    event and event.last and (m_ready & ~paused) & (1<<port)
                    for port,event in enumerate(current.offered))),
                 "drained_old_attempt": bool(paused and any(
                    event and event.last and m_ready & paused & (1<<port)
                    for port,event in enumerate(current.offered)))}
        return pins,notes


def change_word(c,p):
    g = p.journal
    if c is None:
        return 0
    return high((c.epoch,g.epoch_bits),(c.version,p.version_w),(c.mask,g.ports),
                (c.enabled,g.ports),(c.following,g.ports),(low(c.starts,g.sequence_bits),g.ports*g.sequence_bits),
                (c.tag,g.tag_bits))


def beat_word(b,g):
    if b is None:
        return 0
    return high((b.data,8*g.data_bytes),(b.keep,g.data_bytes),(b.last,1),(b.tag,g.tag_bits))


def expected_wires(pins,p):
    g = p.journal
    ready,cp_ready,result,snapshot,paused,native,version,live,busy,versions,cursors,epoch,nxt,earliest = pins
    report,events,source_ready = (native.report,native.offered,native.source_ready) if native else (None,(),False)
    result_word = high((1,1),(result[0],3),(result[1],g.tag_bits),(result[2],p.version_w),
                       (result[3],g.ports),(result[4],g.sequence_bits)) if result else 0
    snapshot_word = high((1,1),(snapshot.epoch,g.epoch_bits),(snapshot.version,p.version_w),
                         (snapshot.next,g.sequence_bits),(snapshot.earliest,g.sequence_bits),(snapshot.members,g.ports),
                         (low(snapshot.versions,p.version_w),g.ports*p.version_w),
                         (low(snapshot.cursors,g.sequence_bits),g.ports*g.sequence_bits)) if snapshot else 0
    per_event = (high((1,1),(e.gap,1),(e.first,1),(e.last,1),(e.sequence,g.sequence_bits),
                      (e.resume,g.sequence_bits),(e.data,g.data_bytes*8),(e.keep,g.data_bytes),(e.tag,g.tag_bits))
                 if e else 0 for e in events)
    event_w = 4+2*g.sequence_bits+9*g.data_bytes+g.tag_bits
    return (ready,source_ready,cp_ready,result_word,snapshot_word,
            high((1,1),(report.status,3),(report.tag,g.tag_bits),(report.sequence,g.sequence_bits)) if report else 0,
            low(per_event,event_w),paused,version,live,busy,low(versions,p.version_w),
            low(cursors,g.sequence_bits),epoch,nxt,earliest)
