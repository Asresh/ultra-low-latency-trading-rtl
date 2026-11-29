"""Independent packet and repair coverage model keyed by absolute sequence."""

from dataclasses import dataclass

from repair_model import high


@dataclass(frozen=True)
class Geometry:
    window: int=5
    retry: int=7
    max_beats: int=3
    data_bytes: int=2
    sw: int=8
    ew: int=4
    session_w: int=6
    tw: int=8

    @property
    def frame_w(self):
        return self.tw+self.max_beats.bit_length()+9*self.max_beats*self.data_bytes

    @property
    def limit(self):
        return (1<<self.sw)-1


@dataclass(frozen=True)
class Frame:
    tag: int
    count: int
    masks: tuple
    beats: tuple

    def word(self,g):
        keep=sum(mask << (i*g.data_bytes) for i,mask in enumerate(self.masks))
        data=sum(beat << (8*i*g.data_bytes) for i,beat in enumerate(self.beats))
        return high((self.tag,g.tw),(self.count,g.max_beats.bit_length()),
                    (keep,g.max_beats*g.data_bytes),(data,8*g.max_beats*g.data_bytes))

    def canonical(self,g):
        if not 1<=self.count<=g.max_beats:
            return None
        data=[]
        for index,(keep,beat) in enumerate(zip(self.masks,self.beats)):
            lanes=[i for i in range(g.data_bytes) if keep & (1<<i)]
            if index<self.count:
                if not lanes or lanes!=list(range(len(lanes))) or (
                    index+1<self.count and len(lanes)!=g.data_bytes):
                    return None
                data.append(beat & ((1<<(8*len(lanes)))-1))
            else:
                if lanes:
                    return None
                data.append(0)
        return Frame(self.tag,self.count,self.masks,tuple(data))


@dataclass(frozen=True)
class Arrival:
    epoch: int
    session: int
    seq: int
    resume: int=0
    frame: Frame=None
    status: int=0
    tag: int=0
    applicable: bool=True


class Receiver:
    def __init__(self,g):
        self.g=g
        self.reset()

    def reset(self):
        self.session=self.epoch=self.next=self.latest=0
        self.covered={}
        self.lost=set()
        self.requested=set()
        self.timeout={}
        self.tx=self.nack=self.control=self.report=None
        self.turn=self.fenced=False
        self.scan=0

    def gap(self):
        gaps=[i for i in range(self.next,min(self.latest,self.next+self.g.window)) if i not in self.covered]
        if not gaps:
            return 0,0
        start=gaps[0]
        stop=start+1
        for seq in gaps[1:]:
            if seq!=stop:
                break
            stop+=1
        return start,stop

    def candidate(self):
        for offset in (*range(self.scan,self.g.window),*range(self.scan)):
            seq=self.next+offset
            if (seq<self.latest and seq not in self.covered and seq not in self.lost
                and not self.timeout.get(seq,0)):
                return seq,offset
        return None

    def classify(self,a,r):
        if not self.session or (a.epoch,a.session)!=(self.epoch,self.session) or (r and not a.applicable):
            return 4,None
        if not r and a.status:
            return (10 if a.resume>a.seq and a.frame is None else 5),None
        if a.seq==self.g.limit:
            return 5,None
        if a.seq<self.next:
            return 2,None
        if a.seq>=self.next+self.g.window:
            return 3,None
        if r and (a.seq not in self.requested or a.tag!=a.seq&((1<<self.g.tw)-1)):
            return 9,None
        if r and a.status:
            if a.frame:
                return 5,None
            if a.status==1 and a.resume>a.seq:
                return 7,None
            if a.status==2 and not a.resume:
                return 8,None
            return 5,None
        frame=a.frame.canonical(self.g) if a.frame else None
        if frame is None or a.resume:
            return 5,None
        if a.seq in self.covered:
            return (1 if self.covered[a.seq]==frame else 6),None
        return 0,frame

    def step(self,reset,cmd,ctl_ready,hint,live,repair,report_ready,n_ready,m_ready):
        if reset:
            self.reset()
            return (0,None,0,0,0,None,None,None,0,0,0,0,0,0,0,0,0,0),{}
        ctl_ready_pin=self.control is None or ctl_ready
        status=None
        if cmd and ctl_ready_pin:
            epoch,old,new,seq=cmd
            status=1 if old!=self.session or new<=self.session else 2 if self.tx or self.nack is not None else 0
        bind=status==0
        req=self.nack
        tx=self.tx
        previous=(self.epoch,self.session,self.next,self.latest,*self.gap(),
                  self.next in self.lost,self.fenced,
                  sum(1<<(seq%self.g.window) for seq in self.covered),
                  sum(1<<(seq%self.g.window) for seq in self.lost))
        room=not bind and (self.report is None or report_ready)
        repair_selected=bool(repair and (not live or self.turn))
        l_ready=room and not repair_selected
        r_ready=room and repair_selected
        h_ready=not bind and bool(self.session)
        pins=(ctl_ready_pin,self.control,h_ready,l_ready,r_ready,self.report,
              (self.epoch,self.session,req) if req is not None else None,
              (self.epoch,self.session,self.next,tx) if tx else None,*previous)
        notes={}
        if ctl_ready:
            self.control=None
        if report_ready:
            self.report=None
        if bind:
            self.epoch,self.session,self.next=epoch,new,seq
            self.latest=seq
            self.covered.clear()
            self.lost.clear()
            self.requested.clear()
            self.timeout.clear()
            self.scan=0
            self.fenced=False
        else:
            chosen=self.candidate()
            a=repair if r_ready else live if l_ready else None
            status_rx,frame=self.classify(a,repair_selected) if a else (None,None)
            if a:
                self.turn=not repair_selected
                self.report=(status_rx,repair_selected,a.seq,a.resume)
                notes[f"report_{status_rx}"]=1
            if hint and h_ready and hint[0]==self.epoch:
                self.latest=max(self.latest,hint[1])
            if a and not repair_selected and (a.epoch,a.session)==(self.epoch,self.session) and self.session:
                if status_rx==10:
                    self.latest=max(self.latest,a.resume)
                if status_rx in (0,1) or (status_rx==3 and a.frame and a.frame.canonical(self.g) and not a.resume):
                    self.latest=max(self.latest,a.seq+1)
            if status_rx==7 and a.seq not in self.covered:
                self.lost.add(a.seq)
                self.latest=max(self.latest,a.resume)
            if status_rx==6:
                self.fenced=True
            self.timeout={seq:left-1 for seq,left in self.timeout.items() if left>1}
            if req is not None and n_ready:
                self.nack=None
                if self.next<=req<self.next+self.g.window:
                    self.requested.add(req)
                    self.timeout[req]=self.g.retry
                notes["nack"]=1
            elif req is None and self.session and not self.fenced and chosen and (
                status_rx!=0 or a.seq!=chosen[0]
            ):
                self.nack,self.scan=chosen[0],(chosen[1]+1)%self.g.window
            if tx and m_ready:
                del self.covered[self.next]
                self.lost.discard(self.next)
                self.requested.discard(self.next)
                self.timeout.pop(self.next,None)
                self.next+=1
                self.tx=None
                notes["delivery"]=1
            elif not tx and not self.fenced:
                # Handoff selection sees pre-edge coverage.
                if self.next in self.covered:
                    self.tx=self.covered[self.next]
            if frame:
                self.covered[a.seq]=frame
                self.lost.discard(a.seq)
        if status is not None:
            self.control=(status,self.session,self.next if bind else previous[2])
        return pins,notes


def encode_input(live,repair,g):
    a=repair or live
    if not a:
        return 0
    frame=a.frame.word(g) if a.frame else 0
    if repair:
        return high((a.status,2),(a.session,g.session_w),(a.epoch,g.ew),(a.seq,g.sw),
                    (a.resume,g.sw),(a.tag,g.tw),(frame,g.frame_w))
    return high((a.epoch,g.ew),(a.session,g.session_w),(a.seq,g.sw),(a.resume,g.sw),
                (a.status,1),(frame,g.frame_w))


def expected_words(pins,g):
    cr,ctl,hr,lr,rr,r,n,m,ep,se,seq,last,lo,hi,blocked,fault,covered,lost=pins
    return (cr,high((1,1),(ctl[0],2),(ctl[1],g.session_w),(ctl[2],g.sw)) if ctl else 0,
            hr,lr,rr,high((1,1),(r[0],4),(r[1],1),(r[2],g.sw),(r[3],g.sw)) if r else 0,
            high((1,1),(n[0],g.ew),(n[1],g.session_w),(n[2],g.sw),(n[2]&((1<<g.tw)-1),g.tw)) if n else 0,
            high((1,1),(m[0],g.ew),(m[1],g.session_w),(m[2],g.sw),(m[3].word(g),g.frame_w)) if m else 0,
            ep,se,seq,last,hi!=0,lo,hi,blocked,fault,covered,lost)
