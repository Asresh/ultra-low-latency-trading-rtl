"""Check drawdown, mark-source discontinuity and policy changes against exact integers."""

from argparse import ArgumentParser
from dataclasses import dataclass
from pathlib import Path
from random import Random

MARK_W, TICK_W, SEQ_W, GEN_W = 11, 8, 5, 4
MAX_GEN, MAX_SEQ = (1 << GEN_W)-1, (1 << SEQ_W)-1
MAX_SIGNED, MIN_SIGNED = (1 << (MARK_W-1))-1, -(1 << (MARK_W-1))
ARM, LIMITS, DISARM, INSPECT = range(4)
OK, BAD_KEY, BAD_FIELDS, STALE, ACTIVE, HALTED, DUPLICATE, SEQUENCE = range(8)
TIME, DRAWDOWN, EXHAUSTED, DISABLED, CONFLICT, WATCHDOG = range(8,14)


@dataclass(frozen=True)
class Control:
    kind: int
    account: int
    tag: int
    generation: int
    limit: int = 0
    age: int = 0
    tick: int = 0
    sequence: int = 0
    mark: int = 0


@dataclass(frozen=True)
class Mark:
    account: int
    tag: int
    generation: int
    tick: int
    sequence: int
    value: int


@dataclass
class Portfolio:
    active: bool = False
    token: int = 0
    peak: int = 0
    value: int = 0
    tick: int = 0
    sequence: int = 0
    limit: int = 0
    age: int = 0
    reason: int = OK

    @property
    def loss(self):
        return self.peak-self.value


def pack(data,widths):
    value=0
    for field,width in zip(data,widths):
        value=(value<<width)|(int(field)&((1<<width)-1))
    return value


class Reference:
    def __init__(self,accounts):
        self.accounts=accounts
        self.reset()

    def reset(self):
        self.ledger=[Portfolio() for _ in range(self.accounts)]
        self.now=None
        self.clock_fault=False
        self.control=self.mark=None

    def control_decision(self,request,tick,time_invalid):
        if request.account>=self.accounts:
            return BAD_KEY
        pc=self.ledger[request.account]
        op=request.kind
        baseline=(request.tick,request.sequence,request.mark)
        limits=(request.limit,request.age)
        if request.generation!=pc.token:
            return STALE
        if op==INSPECT:
            return BAD_FIELDS if any(baseline+limits) else OK
        if time_invalid:
            return TIME
        if pc.reason or (pc.active and tick-pc.tick>pc.age):
            return HALTED
        if pc.token==MAX_GEN:
            return EXHAUSTED
        if op==ARM:
            if pc.active:
                return ACTIVE
            if not all(limits) or request.sequence==MAX_SEQ:
                return BAD_FIELDS
            return OK if 0<=tick-request.tick<=request.age else TIME
        if not pc.active:
            return DISABLED
        shape=not any(baseline) and (all(limits) if op==LIMITS else not any(limits))
        return OK if shape else BAD_FIELDS

    def mark_decision(self,mark,tick,time_invalid):
        if mark.account>=self.accounts:
            return BAD_KEY
        pc=self.ledger[mark.account]
        if mark.generation!=pc.token:
            return STALE
        if not pc.active:
            return DISABLED
        if pc.reason or tick-pc.tick>pc.age:
            return HALTED
        if time_invalid or mark.tick<pc.tick or not 0<=tick-mark.tick<=pc.age:
            return TIME
        if mark.sequence==pc.sequence:
            return DUPLICATE if (mark.tick,mark.value)==(pc.tick,pc.value) else CONFLICT
        if mark.sequence!=pc.sequence+1:
            return SEQUENCE
        return DRAWDOWN if pc.peak-mark.value>=pc.limit else OK

    def faults(self,tick,time_invalid,c,cc,m,mc):
        reasons=[]
        for index,portfolio in enumerate(self.ledger):
            verdict=OK
            if portfolio.active:
                if time_invalid:
                    verdict=TIME
                elif tick-portfolio.tick>portfolio.age:
                    verdict=WATCHDOG
                elif cc==OK and c.account==index and c.kind==LIMITS:
                    if portfolio.loss>=c.limit:
                        verdict=DRAWDOWN
                    elif tick-portfolio.tick>c.age:
                        verdict=WATCHDOG
                elif m and m.account==index and mc in (TIME,SEQUENCE,DRAWDOWN,CONFLICT):
                    verdict=mc
            reasons.append(verdict)
        return reasons

    def apply_control(self,request,status):
        pc=self.ledger[request.account] if request.account<self.accounts else Portfolio()
        if status==OK and request.kind!=INSPECT:
            pc.token+=1
            if request.kind in (ARM,LIMITS):
                pc.limit,pc.age=request.limit,request.age
            if request.kind==ARM:
                pc.active=True
                pc.tick,pc.sequence=request.tick,request.sequence
                pc.peak=pc.value=request.mark
            elif request.kind==DISARM:
                pc.active=False
        self.control=(request.tag,status,pc.reason,request.account,pc.token,pc.active,
                      pc.limit,pc.age,pc.tick,pc.sequence,pc.peak,pc.value)

    def apply_mark(self,mark,status):
        pc=self.ledger[mark.account] if mark.account<self.accounts else Portfolio()
        if status in (OK,DRAWDOWN):
            pc.value=mark.value
            pc.peak=max(pc.peak,pc.value)
            pc.tick,pc.sequence=mark.tick,mark.sequence
        self.mark=(mark.tag,status,mark.account,pc.token,pc.tick,pc.sequence,
                   pc.peak,pc.value,pc.loss)


class Fixture:
    def __init__(self,accounts,seed):
        self.model=Reference(accounts)
        self.key=accounts.bit_length()
        self.rng=Random(seed)
        self.tick=self.tag=0
        self.rows=[]
        self.c_codes=set()
        self.m_codes=set()
        self.reasons=set()
        self.published=0

    def next_tag(self):
        self.tag+=1
        return self.tag

    def c(self,kind,account=0,generation=None,**fields):
        if generation is None:
            generation=self.model.ledger[account].token if account<self.model.accounts else 0
        return Control(kind,account,self.next_tag(),generation,**fields)

    def m(self,sequence,mark,account=0,at=None,generation=None):
        if generation is None:
            generation=self.model.ledger[account].token if account<self.model.accounts else 0
        return Mark(account,self.next_tag(),generation,self.tick if at is None else at,sequence,mark)

    def clock(self,c=None,m=None,*,tick=None,ctl_ready=True,mark_ready=True,reset=False):
        if tick is not None:
            self.tick=tick
        now,r=self.tick,self.model
        time_invalid=r.clock_fault or (r.now is not None and now<r.now)
        ctl_space=r.control is None or ctl_ready
        effective_ctl=c if ctl_space else None
        mark_space=(r.mark is None or mark_ready) and effective_ctl is None
        effective_mark=m if mark_space else None
        cc=r.control_decision(effective_ctl,now,time_invalid) if effective_ctl else None
        mc=r.mark_decision(effective_mark,now,time_invalid) if effective_mark else None
        faults=r.faults(now,time_invalid,effective_ctl,cc,effective_mark,mc)
        active=sum(p.active<<i for i,p in enumerate(r.ledger))
        tripped=sum((p.reason!=OK)<<i for i,p in enumerate(r.ledger))
        live=bool(tripped) or any(faults)
        control=pack((ctl_space,r.control is not None,mark_space,r.mark is not None,live,
                      active,tripped,r.clock_fault),(1,1,1,1,1,r.accounts,r.accounts,1))
        config_reply=pack(r.control,(16,4,4,self.key,GEN_W,1,MARK_W,TICK_W,TICK_W,SEQ_W,MARK_W,MARK_W)) if r.control else 0
        mark_reply=pack(r.mark,(16,4,self.key,GEN_W,TICK_W,SEQ_W,MARK_W,MARK_W,MARK_W)) if r.mark else 0
        cmd=c or Control(0,0,0,0)
        data=m or Mark(0,0,0,0,0,0)
        in_word=pack((reset,now,c is not None,ctl_ready,cmd.kind,cmd.account,cmd.tag,
                      cmd.generation,cmd.limit,cmd.age,cmd.tick,cmd.sequence,cmd.mark,
                      m is not None,mark_ready,data.account,data.tag,data.generation,
                      data.tick,data.sequence,data.value),
                     (1,TICK_W,1,1,2,self.key,16,GEN_W,MARK_W,TICK_W,TICK_W,SEQ_W,MARK_W,
                      1,1,self.key,16,GEN_W,TICK_W,SEQ_W,MARK_W))
        self.rows.append(f"{in_word:x} {control:x} {config_reply:x} {mark_reply:x}")
        if reset:
            r.reset()
            return False,False
        if ctl_ready:
            r.control=None
        if mark_ready:
            r.mark=None
        if not time_invalid:
            r.now=now
        else:
            r.clock_fault=True
        for portfolio,reason in zip(r.ledger,faults):
            if reason and not portfolio.reason:
                portfolio.reason=reason
                self.reasons.add(reason)
        if effective_ctl:
            r.apply_control(effective_ctl,cc)
            self.c_codes.add(cc)
        if effective_mark:
            r.apply_mark(effective_mark,mc)
            self.m_codes.add(mc)
            self.published+=mc in (OK,DRAWDOWN)
        return ctl_space,mark_space

    def configure(self,kind,account=0,at=None,**fields):
        assert self.clock(self.c(kind,account,**fields),tick=at)[0]

    def feed(self,sequence,value,account=0,at=None,when=None,**fields):
        sample=self.m(sequence,value,account,at=when if when is not None else at,**fields)
        assert self.clock(m=sample,tick=at)[1]

    def arm(self,*,account=0,tick=10,seq=3,value=-20,limit=25,age=8):
        self.configure(ARM,account,at=tick,limit=limit,age=age,tick=tick,sequence=seq,mark=value)

    def directed(self):
        self.clock(reset=True,tick=10)
        self.configure(INSPECT,self.model.accounts)
        self.configure(INSPECT,generation=1)
        self.configure(INSPECT,limit=1)
        self.configure(DISARM)
        self.feed(0,7)
        self.feed(0,7,self.model.accounts)
        self.configure(ARM,limit=10,age=2,tick=11)
        self.arm()
        self.configure(ARM,limit=5,age=1)
        self.feed(4,10,at=11)
        self.feed(4,10,at=11)
        self.feed(5,-15,at=12)
        self.configure(DISARM)
        self.configure(INSPECT)
        self.clock(reset=True,tick=10)
        self.arm(value=MAX_SIGNED,limit=(1<<MARK_W)-1)
        self.feed(4,MIN_SIGNED,at=10)
        self.clock(reset=True,tick=10)
        self.arm()
        self.feed(3,-19,at=10)
        self.clock(reset=True,tick=10)
        self.arm()
        self.feed(6,1,at=10)
        self.clock(reset=True,tick=10)
        self.arm()
        self.feed(4,1,at=10,when=11)
        self.clock(reset=True,tick=10)
        self.arm()
        self.feed(4,1,at=10,generation=0)
        self.clock(tick=18)
        self.feed(4,1,at=19)
        self.configure(INSPECT)
        self.clock(reset=True,tick=10)
        self.arm()
        self.feed(4,-32,at=13)
        self.configure(LIMITS,limit=12,age=8)
        self.clock(reset=True,tick=10)
        self.arm()
        self.configure(LIMITS,at=14,limit=25,age=3)
        self.clock(reset=True,tick=10)
        self.arm()
        self.clock(tick=9)
        self.configure(INSPECT)
        self.clock(reset=True,tick=10)
        self.arm()
        for _ in range(1,MAX_GEN):
            self.configure(LIMITS,limit=20,age=8)
        self.configure(DISARM)
        self.clock(reset=True,tick=10)

    def exercise(self,cycles):
        p=self.model
        c=m=None
        for edge in range(cycles):
            if edge%83==0:
                self.clock(reset=True,tick=10)
                c=m=None
            account=self.rng.randrange(p.accounts)
            pc=p.ledger[account]
            tick=min(255,self.tick+self.rng.randrange(2))
            if c is None and self.rng.randrange(5)==0:
                roll=self.rng.randrange(4)
                if not pc.active:
                    c=self.c(ARM,account,limit=30,age=13,tick=tick,mark=self.rng.randrange(-20,20))
                elif roll==0:
                    c=self.c(DISARM,account)
                elif roll==1:
                    c=self.c(INSPECT,account)
                else:
                    c=self.c(LIMITS,account,limit=self.rng.randrange(1,35),age=13)
            if m is None and self.rng.randrange(3)>0:
                sequence=min(MAX_SEQ,pc.sequence+1)
                mark=pc.value+self.rng.randrange(-9,12)
                m=self.m(sequence,mark,account,at=tick)
            can_c,can_m=self.clock(c,m,tick=tick,ctl_ready=self.rng.randrange(5)>0,
                                   mark_ready=self.rng.randrange(5)>0)
            if can_c:
                c=None
            if can_m:
                m=None
        self.clock(c,m)
        if c is not None and m is not None:
            self.clock(m=m)
        self.clock()


def main():
    cli=ArgumentParser(description=__doc__)
    cli.add_argument("path",type=Path)
    cli.add_argument("--accounts",type=int,required=True)
    cli.add_argument("--cycles",type=int,default=1300)
    cli.add_argument("--seed",type=int,default=38319)
    args=cli.parse_args()
    tape=Fixture(args.accounts,args.seed)
    tape.directed()
    tape.exercise(args.cycles)
    assert {TIME,SEQUENCE,DRAWDOWN,CONFLICT,WATCHDOG} <= tape.reasons
    assert {OK,BAD_KEY,BAD_FIELDS,STALE,ACTIVE,HALTED,TIME,EXHAUSTED,DISABLED}<=tape.c_codes
    assert {OK,BAD_KEY,STALE,HALTED,DUPLICATE,SEQUENCE,TIME,DRAWDOWN,DISABLED,CONFLICT}<=tape.m_codes
    args.path.write_text("\n".join(tape.rows)+"\n")
    print(f"Drawdown oracle: {len(tape.rows)} clocks, {tape.published} accepted marks, {tape.reasons=}")


if __name__=="__main__":
    main()
