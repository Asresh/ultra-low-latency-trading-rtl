"""Independent request batching and the native one-shot replay composition."""

from dataclasses import dataclass, field

from replay_model import Configuration, Geometry, Input, Op, ReplayJournal


def high(*items):
    result=0
    for value,width in items:
        assert 0 <= value < 1<<width, (value,width)
        result=result<<width | int(value)
    return result


def low(values,width):
    return sum(int(value) << (i*width) for i,value in enumerate(values))


@dataclass(frozen=True)
class Profile:
    peers: int=3
    entries: int=3
    wait: int=4
    live: int=1
    retain: int=3
    max_beats: int=3
    data_bytes: int=2
    sw: int=7
    ew: int=4
    pw: int=6
    tw: int=8

    @property
    def native(self):
        return Geometry(self.live+1,self.retain,self.max_beats,self.data_bytes,self.sw,self.ew,self.tw)

    @property
    def repair_w(self):
        return 2+self.pw+self.ew+2*self.sw+2*self.tw+self.max_beats.bit_length()+9*self.data_bytes*self.max_beats


@dataclass(frozen=True)
class Nack:
    peer: int
    session: int
    epoch: int
    sequence: int
    tag: int

    def fields(self,g):
        return ((self.peer,g.peers.bit_length()),(self.session,g.pw),(self.epoch,g.ew),
                (self.sequence,g.sw),(self.tag,g.tw))


@dataclass
class Batch:
    identity: tuple
    eligible_at: int
    audience: dict = field(default_factory=dict)
    revoked: set = field(default_factory=set)


class Repair:
    def __init__(self,g):
        self.g=g
        self.reset()

    def reset(self):
        self.cycle=0
        self.table=[None]*self.g.entries
        self.active=None
        self.phase="idle"
        self.cursor=0
        self.reply=None
        self.deliveries={}
        self.beats=[]
        self.status=0
        self.resume=0

    def seek(self):
        if self.phase!="seek":
            return None
        epoch,seq=self.table[self.active].identity
        return Configuration(Op.REPLAY,self.g.live,epoch,seq)

    def accepting_proof(self):
        return self.phase=="reply"

    def reading(self):
        return self.phase=="fetch"

    def pack_result(self,peer):
        g=self.g
        batch=self.table[self.active]
        epoch,seq=batch.identity
        session,client_tag=batch.audience[peer]
        count=len(self.beats) if self.status==0 else 0
        keep=low((b.keep for b in self.beats),g.data_bytes) if count else 0
        data=low((b.data for b in self.beats),8*g.data_bytes) if count else 0
        return high((self.status,2),(session,g.pw),(epoch,g.ew),(seq,g.sw),(self.resume,g.sw),
                    (client_tag,g.tw),(self.beats[0].tag if count else 0,g.tw),
                    (count,g.max_beats.bit_length()),(keep,g.max_beats*g.data_bytes),
                    (data,g.max_beats*g.data_bytes*8))

    def step(self,reset,nack,n_ready,enabled,sessions,ready,journal,source_cfg_fire):
        g=self.g
        if reset:
            self.reset()
            return (0,0,0,0,0,0,0),{}
        notice_status=self.status
        accept=self.reply is None or n_ready
        offers=applicable=0
        delivered=[]
        for peer in self.deliveries:
            original=self.table[self.active].audience[peer][0]
            authorized=bool(enabled & (1<<peer) and original==sessions[peer] and self.deliveries[peer])
            offers|=1<<peer
            applicable|=authorized<<peer
            delivered.append((peer,self.pack_result(peer)))
            self.deliveries[peer]=authorized
        output=(int(accept),int(self.reply is not None),self.reply or 0,offers,applicable,
                sum(payload<<(peer*g.repair_w) for peer,payload in delivered),
                sum(batch is not None for batch in self.table))

        def live(batch,peer):
            return (peer in batch.audience and peer not in batch.revoked and enabled & (1<<peer) and
                    batch.audience[peer][0]==sessions[peer])

        matches=[]
        if nack is not None:
            matches=[index for index,b in enumerate(self.table)
                     if b is not None and b.identity==(nack.epoch,nack.sequence)]
        have_duplicate=any(live(self.table[index],nack.peer) for index in matches)
        pending=next((index for index in matches if index!=self.active),None)
        free=next((index for index,b in enumerate(self.table) if b is None),None)
        action=None
        if accept:
            self.reply=None
        if nack is not None and accept:
            p=nack.peer
            if p>=g.peers:
                result=3
            elif not enabled & (1<<p) or not nack.session or nack.session!=sessions[p]:
                result=4
            elif nack.epoch!=journal.epoch:
                result=5
            elif nack.sequence>=journal.next_sequence:
                result=6
            elif have_duplicate:
                result=2
            elif pending is not None:
                action=pending
                result=1
            elif free is not None:
                action=free
                result=0
            else:
                result=7
            self.reply=high((result,3),*nack.fields(g))
        else:
            result=None

        launch=None
        if self.phase=="idle":
            for step in range(g.entries):
                index=(self.cursor+step)%g.entries
                b=self.table[index]
                if b is not None and self.cycle>=b.eligible_at and any(live(b,p) for p in b.audience):
                    launch=index
                    break

        # Pending audiences are cleared when their session changes. Active
        # published recipients retain the original fields for immutable holds.
        recipients={}
        if self.active is not None:
            b=self.table[self.active]
            recipients={p:True for p in b.audience if live(b,p)}
        for index,batch in enumerate(self.table):
            if batch is not None and index!=self.active:
                batch.audience={p:v for p,v in batch.audience.items() if live(batch,p)}
                if not batch.audience and index!=action:
                    self.table[index]=None
        if action is not None:
            if self.table[action] is None:
                self.table[action]=Batch((nack.epoch,nack.sequence),self.cycle+g.wait+1)
            self.table[action].audience[nack.peer]=(nack.session,nack.tag)

        sent=int(source_cfg_fire and self.phase=="seek")
        if self.phase=="idle" and launch is not None:
            self.active=launch
            self.cursor=(launch+1)%g.entries
            self.phase="seek"
            self.beats=[]
            self.status=self.resume=0
        elif self.phase=="seek" and source_cfg_fire:
            self.phase="reply"
        elif self.phase=="reply" and journal.cfg_report is not None:
            self.phase="fetch" if journal.cfg_report.status==0 else "deliver"
            if self.phase=="deliver":
                self.status=2
                self.deliveries=recipients
        elif self.phase=="fetch":
            event=journal.offered[g.live]
            if event is not None:
                if not event.gap:
                    self.beats.append(event)
                if event.last:
                    self.status=int(event.gap)
                    self.resume=event.resume
                    self.deliveries=recipients
                    self.phase="deliver"
        elif self.phase=="deliver":
            self.deliveries={p:v for p,v in self.deliveries.items() if not ready & (1<<p)}
            if not self.deliveries:
                self.table[self.active]=None
                self.active=None
                self.phase="idle"

        if self.active is not None and self.phase!="idle":
            # Keep original response fields but remember removal for future
            # duplicate detection and for the final recipient snapshot.
            batch=self.table[self.active]
            if self.phase!="deliver":
                batch.audience={p:v for p,v in batch.audience.items() if live(batch,p)}
            else:
                batch.revoked.update(p for p in batch.audience if not live(batch,p))

        self.cycle+=1
        return output,{"receipt":result,"seeks":sent,"repaired":bin(applicable & ready).count("1"),
                       "waived":bin(offers & ~applicable & ready).count("1"),
                       "misses":bin(applicable & ready).count("1") if notice_status==1 else 0}


class System:
    def __init__(self,g):
        self.g=g
        self.native=ReplayJournal(g.native,one_shot_port=g.live)
        self.repair=Repair(g)
        self.owner=False
        self.original_port=None
        self.host_reply=None

    def step(self,reset,epoch,seed,beat,report_read,host,host_read,live_ready,
             enabled,sessions,nack,nack_read,repair_ready):
        g=self.g
        probe=Input(reset=reset,report_ready=report_read,cfg_report_ready=not self.owner or self.repair.accepting_proof())
        current=self.native.sample(probe)
        seek=self.repair.seek()
        accept_host=not reset and seek is None and current.cfg_ready and self.original_port is None and (
            self.host_reply is None or host_read)
        cfg=seek if seek is not None else host if accept_host else None
        if cfg is not None and seek is None and cfg.port>=g.live:
            cfg=Configuration(cfg.op,g.live+1,cfg.epoch,cfg.sequence,cfg.tag)
        pin=Input(reset,epoch,seed,cfg,beat,live_ready | int(self.repair.reading())<<g.live,
                  report_read,probe.cfg_report_ready)
        report=self.host_reply if not reset else None
        responses,stats=self.repair.step(reset,nack,nack_read,enabled,sessions,repair_ready,current,
                                         seek is not None and current.cfg_ready)
        events=current.offered[:g.live]
        fields=(int(current.source_ready),int(current.report is not None),0 if current.report is None else
                high((current.report.status,3),(current.report.tag,g.tw),(current.report.sequence,g.sw)),
                int(accept_host),int(report is not None),report or 0,
                low((e is not None for e in events),1),
                low((0 if e is None else high((e.gap,1),(e.first,1),(e.last,1),(e.sequence,g.sw),
                     (e.resume,g.sw),(e.data,g.data_bytes*8),(e.keep,g.data_bytes),(e.tag,g.tw))
                     for e in events),3+2*g.sw+9*g.data_bytes+g.tw),
                current.epoch,current.next_sequence,current.earliest,*responses)
        if reset:
            self.owner=False
            self.original_port=self.host_reply=None
        else:
            if host_read:
                self.host_reply=None
            if not self.owner and current.cfg_report is not None:
                c=current.cfg_report
                self.host_reply=high((c.status,3),(c.op,2),(self.original_port,g.live.bit_length()),
                                     (c.tag,g.tw),(c.enabled,1),(c.cursor,g.sw))
                self.original_port=None
            if cfg is not None and current.cfg_ready:
                self.owner=seek is not None
                if not self.owner:
                    self.original_port=host.port
        self.native.step(pin)
        return fields,stats
