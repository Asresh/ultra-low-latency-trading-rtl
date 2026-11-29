"""Independent queued ownership and native-notice correlation model."""

from collections import deque
from dataclasses import dataclass, replace

from ouch_model import COMMAND_WIDTHS, NOTICE_WIDTHS, Command, CommandKind, NoticeKind


def high(*fields):
    word=0
    for value,width in fields:
        assert 0 <= int(value) < 1<<width,(value,width)
        word=word<<width|int(value)
    return word


def lanes(values,width):
    return sum(value<<(index*width) for index,value in enumerate(values))


@dataclass(frozen=True)
class Geometry:
    producers: int=3
    depth: int=3
    slots: int=4
    genw: int=3

    @property
    def pw(self):
        return self.producers.bit_length()


@dataclass(frozen=True)
class Item:
    generation: int
    command: Command


@dataclass(frozen=True)
class Change:
    slot: int
    owner: int
    enabled: bool
    expected: int


class Mailboxes:
    def __init__(self,g):
        self.g=g
        self.reset()

    def reset(self):
        self.owners=[None]*self.g.slots
        self.generations=[0]*self.g.slots
        self.queues=[deque() for _ in range(self.g.producers)]
        self.results=[None]*self.g.producers
        self.cursor=0
        self.phase=0
        self.inflight=None
        self.public=None
        self.control=None
        self.fault=False

    def eligible(self,producer,item):
        c=item.command
        if c.slot>=self.g.slots:
            return 2
        if self.owners[c.slot]!=producer:
            return 3
        if self.generations[c.slot]!=item.generation:
            return 4
        if (c.kind>CommandKind.QUERY or
            (c.kind in (CommandKind.ENTER,CommandKind.REPLACE) and c.ref) or
            (c.kind==CommandKind.REPLACE and not c.prev) or
            (c.kind in (CommandKind.CANCEL,CommandKind.RETRY) and not c.ref)):
            return 1
        return 0

    def ctl_code(self,c,live,pending,broken):
        if self.fault or broken:
            return 7
        if c.slot>=self.g.slots or (c.enabled and c.owner>=self.g.producers) or (not c.enabled and c.owner):
            return 1
        if c.expected!=self.generations[c.slot]:
            return 2
        if self.owners[c.slot]==(c.owner if c.enabled else None):
            return 4
        if live or pending:
            return 3
        if self.inflight and self.inflight[1].command.slot==c.slot:
            return 5
        if any(row.command.slot==c.slot and code==0 for q in self.queues for row,code in q):
            return 5
        if self.generations[c.slot]==(1<<self.g.genw)-1:
            return 6
        return 0

    def step(self,reset,offers,result_ready,change,ctl_ready,live,pending,hwm,native_ready,inbound,notice_ready):
        g=self.g
        if reset:
            self.reset()
            return (0,tuple(self.results),0,None,None,0,None,0,0,0,0,0,0),{}
        native=self.inflight[1].command if self.phase==1 else None
        audit_ready=self.public is None or notice_ready
        local_result=bool(inbound and audit_ready and inbound.kind==NoticeKind.COMMAND)
        fired=bool(native and native_ready)
        waiting=self.phase==2 or fired
        matches=False
        if waiting and inbound:
            sent=self.inflight[1].command
            matches=(inbound.slot,inbound.tag)==(sent.slot,sent.tag) and (
                sent.kind==CommandKind.QUERY or sent.ref==inbound.ref)
        broken=local_result and not matches

        ctl_ready_pin=self.control is None or ctl_ready
        status=self.ctl_code(change,live,pending,broken) if change and ctl_ready_pin else None
        assign_owner=status==0
        p=min((producer for producer in range(g.producers)
               if self.queues[producer] and (self.results[producer] is None or result_ready & (1<<producer))),
              key=lambda source:(source-self.cursor)%g.producers,default=None)
        choose=self.phase==0 and p is not None and not self.fault and not broken
        ready=0
        for index,row in enumerate(offers):
            slot=row.command.slot if row else 0
            if not self.fault and not broken and not (assign_owner and slot==change.slot) and (
                len(self.queues[index])<g.depth or choose and p==index
            ):
                ready |= 1<<index
        owned=lanes((o is not None for o in self.owners),1)
        pins=(ready,tuple(self.results),ctl_ready_pin,self.control,native,audit_ready,self.public,owned,
              lanes((o or 0 for o in self.owners),g.pw),lanes(self.generations,g.genw),
              lanes(map(len,self.queues),g.depth.bit_length()),self.phase,self.fault)
        accepted=[(index,row,self.eligible(index,row)) for index,row in enumerate(offers)
                  if row is not None and ready & (1<<index)]
        notes={}
        for index in range(g.producers):
            if result_ready & (1<<index):
                self.results[index]=None
        if ctl_ready:
            self.control=None
        if status is not None:
            slot=change.slot
            if assign_owner:
                self.owners[slot]=change.owner if change.enabled else None
                self.generations[slot]+=1
            owner=self.owners[slot] if slot<g.slots else None
            generation=self.generations[slot] if slot<g.slots else 0
            self.control=(status,slot,owner or 0,owner is not None,generation)
            notes[f"control_{status}"]=1
        prior_fault=self.fault
        if notice_ready:
            self.public=None
        if inbound and audit_ready:
            self.public=inbound
        if broken:
            self.fault=True
        if choose:
            chosen,code=self.queues[p].popleft()
            code=code or self.eligible(p,chosen)
            c=chosen.command
            if code==0 and c.kind in (CommandKind.ENTER,CommandKind.REPLACE):
                if hwm==0xffffffff:
                    code=5
                else:
                    c=replace(c,ref=hwm+1)
            if code:
                self.results[p]=(code,c.tag,c.slot,chosen.generation,0,0)
                notes[f"result_{code}"]=1
            else:
                self.inflight=(p,Item(chosen.generation,c))
                self.phase=1
            self.cursor=(p+1)%g.producers
        for index,row,code in accepted:
            self.queues[index].append((row,code))
        if fired:
            self.phase=2
            notes["native"]=1
        if local_result and waiting:
            source,completed=self.inflight
            good=matches and not prior_fault
            c=completed.command
            self.results[source]=(0 if good else 6,c.tag,c.slot,completed.generation,
                                  inbound.ref if good else c.ref,inbound.status if good else 0)
            self.inflight=None
            self.phase=0
        return pins,notes


COMMAND_W=sum(COMMAND_WIDTHS)
NOTICE_W=sum(NOTICE_WIDTHS)


def expected_words(pins,g):
    ready,results,cr,ctl,n,ar,a,*obs=pins
    words=[0 if item is None else high((1,1),(item[0],3),(item[1],16),(item[2],8),
                                      (item[3],g.genw),(item[4],32),(item[5],8)) for item in results]
    control=0 if ctl is None else high((1,1),(ctl[0],3),(ctl[1],8),(ctl[2],g.pw),(ctl[3],1),(ctl[4],g.genw))
    return (ready,lanes(words,68+g.genw),cr,control,(1<<COMMAND_W)|n.pack() if n else 0,ar,
            (1<<NOTICE_W)|a.pack() if a else 0,*obs)
