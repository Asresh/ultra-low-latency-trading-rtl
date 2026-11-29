"""Dictionary-based reference for independent exact execution streams."""

from collections import OrderedDict
from dataclasses import dataclass, field

def pack(items,width):
    return sum(int(value) << (index*width) for index,value in enumerate(items))



def bits(*fields):
    word = 0
    for value,width in fields:
        assert 0 <= int(value) < (1 << width), (value,width)
        word = (word << width) | int(value)
    return word


@dataclass(frozen=True)
class Geometry:
    namespaces: int=3
    depth: int=4
    gw: int=4
    sw: int=8

    @property
    def nw(self):
        return self.namespaces.bit_length()


@dataclass(frozen=True)
class Evidence:
    ns: int
    generation: int
    ordinal: int
    data: int


@dataclass(frozen=True)
class Attach:
    ns: int
    lane: int
    expected: int
    generation: int
    start: int
    tag: int


@dataclass
class Stream:
    generation: int=0
    next: int=0
    socket: int=0
    need: int=None
    fence: bool=False
    records: OrderedDict=field(default_factory=OrderedDict)

    @property
    def earliest(self):
        return next(iter(self.records),self.next)


class Gate:
    def __init__(self,g):
        self.g = g
        self.reset()

    def reset(self):
        self.streams = [Stream() for _ in range(self.g.namespaces*2)]
        self.offers = [None,None]
        self.replies = [None,None]
        self.control = None

    def stream(self,ns,lane):
        return self.streams[2*ns+lane] if ns<self.g.namespaces else None

    def attach_status(self,c):
        stream = self.stream(c.ns,c.lane)
        if stream is None:
            return 1
        if c.expected!=stream.generation or c.generation<=stream.generation:
            return 2
        if self.offers[c.lane] and self.offers[c.lane].ns==c.ns:
            return 3
        if stream.generation and not stream.earliest<=c.start<=stream.next:
            return 4
        if stream.need is not None and c.start>stream.need:
            return 5
        return 0

    def observe(self,lane,offer):
        stream = self.stream(offer.ns,lane)
        expected = 0 if stream is None else stream.socket
        historical = 0
        if stream is None:
            status=8
        elif not offer.generation or stream.generation!=offer.generation:
            status=6
        elif stream.fence:
            status=7
        elif offer.ordinal>stream.socket:
            status=4
            stream.fence=True
        elif offer.ordinal==stream.next:
            if stream.next==(1<<self.g.sw)-1:
                status=9
            else:
                self.offers[lane]=offer
                return
        elif offer.ordinal not in stream.records:
            status=5
        else:
            historical=stream.records[offer.ordinal]
            if historical!=offer.data:
                status=3
                stream.fence=True
                stream.need=min(stream.need,offer.ordinal) if stream.need is not None else offer.ordinal
            elif offer.ordinal==stream.socket:
                status=1
                stream.socket+=1
                stream.need=stream.socket if stream.socket<stream.next else None
            else:
                status=2
        self.replies[lane]=(status,offer,expected,historical)

    def cycle(self,rst,cmd,ctl_ready,raw,report_ready,out_ready):
        if rst:
            self.reset()
            return (0,(None,None),(None,None),False,None,0,0,0,0,0,0),{}
        ready = self.control is None or ctl_ready
        status = self.attach_status(cmd) if ready and cmd else None
        current = (tuple(self.offers),tuple(self.replies),ready,self.control,
                   pack((st.fence for st in self.streams),1),
                   pack((st.need is not None for st in self.streams),1),
                   pack((st.generation for st in self.streams),self.g.gw),
                   pack((st.next for st in self.streams),self.g.sw),
                   pack((st.socket for st in self.streams),self.g.sw),
                   pack((st.need or 0 for st in self.streams),self.g.sw))
        accepting = 0
        for lane,record in enumerate(raw):
            ns = record.ns if record else 0
            if (self.offers[lane] is None and (self.replies[lane] is None or report_ready & (1<<lane))
                and (status!=0 or not (cmd.lane==lane and cmd.ns==ns))):
                accepting |= 1<<lane
        if ctl_ready:
            self.control=None
        if status is not None:
            stream=self.stream(cmd.ns,cmd.lane)
            if status==0:
                if stream.generation==0:
                    stream.next=cmd.start
                stream.socket=cmd.start
                stream.need=cmd.start if cmd.start<stream.next else None
                stream.fence=False
                stream.generation=cmd.generation
            self.control=(status,cmd,stream.generation if stream else 0,
                          stream.next if stream else 0,stream.earliest if stream else 0)

        notes={}
        for lane in range(2):
            if report_ready & (1<<lane):
                self.replies[lane]=None
            offer=self.offers[lane]
            if offer and out_ready & (1<<lane):
                stream=self.stream(offer.ns,lane)
                assert stream.next==stream.socket==offer.ordinal
                stream.records[offer.ordinal]=offer.data
                if len(stream.records)>self.g.depth:
                    stream.records.popitem(last=False)
                stream.next+=1
                stream.socket+=1
                self.offers[lane]=None
                self.replies[lane]=(0,offer,offer.ordinal,0)
                notes["native"]=notes.get("native",0)+1
            elif raw[lane] and accepting & (1<<lane):
                self.observe(lane,raw[lane])
                if self.replies[lane] is not None:
                    name=f"status_{self.replies[lane][0]}"
                    notes[name]=notes.get(name,0)+1
        return (accepting,*current),notes


def input_word(record,g):
    if record is None:
        return 0
    return bits((record.ns,g.nw),(record.generation,g.gw),(record.ordinal,g.sw),(record.data,163))


def command_word(c,g):
    if c is None:
        return 0
    return bits((c.ns,g.nw),(c.lane,1),(c.expected,g.gw),(c.generation,g.gw),(c.start,g.sw),(c.tag,16))


def expected_words(pins,g):
    ready,offers,responses,cr,ctl,*obs=pins
    streams=pack((bits((1,1),(o.ns,g.nw),(o.data,163)) if o else 0 for o in offers),1+g.nw+163)
    receipts=[]
    for r in responses:
        if not r:
            receipts.append(0)
            continue
        code,e,expected,prior=r
        receipts.append(bits((1,1),(code,4),(e.ns,g.nw),(e.generation,g.gw),(e.ordinal,g.sw),
                             (expected,g.sw),(prior,163),(e.data,163)))
    ctl_word=0
    if ctl:
        status,c,gen,sequence,earliest=ctl
        ctl_word=bits((1,1),(status,3),(c.ns,g.nw),(c.lane,1),(c.tag,16),(gen,g.gw),
                      (sequence,g.sw),(earliest,g.sw))
    return (ready,streams,pack(receipts,1+4+g.nw+g.gw+2*g.sw+326),cr,ctl_word,*obs)
