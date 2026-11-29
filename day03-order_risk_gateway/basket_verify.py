"""Independent transactional oracle for the native Day 03 basket composition."""

from argparse import ArgumentParser
from collections import Counter
from copy import deepcopy
from dataclasses import astuple, dataclass
from enum import IntEnum
from pathlib import Path
from random import Random

from portfolio_model import Caps, Control, ControlOp, PortfolioModel
from risk_model import Key, Operation, Policy, Profile, Request, Status, bits_for, encode_reply


class Act(IntEnum):
    RESET = 0
    NATIVE_POLICY = 1
    PORTFOLIO_CONTROL = 2
    PORTFOLIO_REPLY = 3
    ORDER = 4
    ORDER_REPLY = 5
    START = 6
    ROW = 7
    PREPARED = 8
    DECISION = 9
    DONE = 10
    MEMBER = 11
    HOLD = 12
    HALT = 13
    BAD_RECEIPT = 14
    COVERAGE = 15


class Verdict(IntEnum):
    COMMITTED = 0
    BAD_ID = 1
    BAD_COUNT = 2
    BAD_ROW = 3
    STALE_EPOCH = 4
    NATIVE_DENIED = 5
    HALTED = 6
    ABORTED = 7
    BAD_RECEIPT = 8


def concat(values, widths):
    word = 0
    assert len(values) == len(widths)
    for value, width in zip(values,widths):
        assert 0 <= value < 1 << width, (value,width)
        word = (word << width) + value
    return word


@dataclass(frozen=True)
class Geometry:
    profile: Profile
    legs: int = 4

    @property
    def a(self):
        return bits_for(self.profile.accounts)

    @property
    def i(self):
        return bits_for(self.profile.instruments)

    @property
    def s(self):
        return bits_for(self.profile.slots)

    @property
    def c(self):
        return bits_for(self.profile.slots+1)

    @property
    def n(self):
        return self.profile.notional_bits

    @property
    def t(self):
        return self.n+bits_for(self.profile.slots+2*self.profile.accounts*self.profile.instruments+1)

    @property
    def l(self):
        return bits_for(self.legs+1)

    @property
    def request_widths(self):
        p=self.profile
        return 3,p.tag_bits,self.a,self.i,1,self.s,p.generation_bits,p.event_bits,p.price_bits,p.qty_bits

    @property
    def native_width(self):
        return sum(self.request_widths)+6+3*self.n+self.c

    @property
    def receipt_width(self):
        return self.native_width+3+4*self.t+2*self.c+32

    def policy(self, key, rule):
        p=self.profile
        widths=self.a,self.i,1,1,p.price_bits,p.price_bits,p.qty_bits,self.n,self.c
        return concat((*key,*astuple(rule)),widths)

    def control(self, item):
        widths=2,1,self.a,3,self.t,self.c,self.t,32
        return concat(astuple(item),widths)

    def control_reply(self, receipt):
        widths=3,3,self.t,self.c,self.t,self.t,self.t,self.c,32
        return concat((receipt.status,*receipt.caps.wire_fields(),*astuple(receipt.exposure),receipt.epoch),widths)

    def receipt(self, result):
        widths=self.native_width,3,self.t,self.t,self.c,self.t,self.t,self.c,32
        return concat((encode_reply(self.profile,result.decision),result.reason,*astuple(result.account),
                       *astuple(result.firm),result.epoch),widths)

    def order(self, request):
        return concat(astuple(request),self.request_widths)

    def leg(self, request):
        p=self.profile
        widths=p.tag_bits,self.a,self.i,1,self.s,p.price_bits,p.qty_bits
        values=request.tag,request.account,request.instrument,request.sell,request.slot,request.price,request.qty
        return concat(values,widths)

    def bench_parameters(self):
        p=self.profile
        return {
            "NUM_ACCOUNTS":p.accounts,"NUM_INSTRUMENTS":p.instruments,"ORDER_SLOTS":p.slots,
            "TAG_W":p.tag_bits,"PRICE_W":p.price_bits,"QTY_W":p.qty_bits,
            "GEN_W":p.generation_bits,"EVENT_W":p.event_bits,"MAX_LEGS":self.legs,
        }


PROFILES = {
    "normal": Geometry(Profile("basket-normal",3,3,5,8,8,4,5)),
    "wide": Geometry(Profile("basket-wide",2,3,7,24,16,6,7)),
    "small": Geometry(Profile("basket-small",1,1,3,8,8,3,4),3),
}


class Scenario:
    def __init__(self, geometry, seed):
        self.g=geometry
        self.p=geometry.profile
        self.rng=Random(seed)
        self.vectors=[]
        self.verdicts=Counter()

    def emit(self, action, *fields):
        assert len(fields)<=6
        self.vectors.append(f"{int(action)} "+" ".join(f"{int(value):x}" for value in
                            (*fields,*([0]*(6-len(fields))))))

    def reset(self):
        self.live=PortfolioModel(self.p)
        self.highest=0
        self.tag=0
        self.foreign_rows=0
        self.foreign_decisions=0
        self.emit(Act.RESET)

    def next_tag(self):
        self.tag=(self.tag+1) % (1<<self.p.tag_bits)
        return self.tag

    def configure(self, key, policy=None):
        policy=policy or Policy(1,1,self.p.max_price,self.p.max_qty,self.p.max_notional,self.p.slots)
        self.live.write_native_policy(key,policy)
        self.emit(Act.NATIVE_POLICY,self.g.policy(key,policy))

    def configure_all(self):
        for account in range(self.p.accounts):
            for instrument in range(self.p.instruments):
                self.configure(Key(account,instrument,0))
                self.configure(Key(account,instrument,1))

    def control(self, item, *, hold=False):
        self.emit(Act.PORTFOLIO_CONTROL,self.g.control(item))
        response=self.live.control(item)
        if not hold:
            self.emit(Act.PORTFOLIO_REPLY,self.g.control_reply(response),self.rng.randrange(3))
        return response

    def use_caps(self, account, caps):
        self.control(Control(ControlOp.SET,int(account is None),account or 0,*caps.wire_fields()))

    def roundtrip(self, operation, key, slot, *, price=0, qty=0, gen=0, event=0, hold=False):
        request=Request(operation,self.next_tag(),*key,slot,gen,event,price,qty)
        self.emit(Act.ORDER,self.g.order(request))
        receipt=self.live.transact(request)
        if not hold:
            self.read_order(receipt)
        return receipt

    def read_order(self, receipt):
        self.emit(Act.ORDER_REPLY,self.g.receipt(receipt),self.rng.randrange(3))

    def leg(self, key, slot, price, qty):
        return Request(Operation.NEW,self.next_tag(),*key,slot,0,0,price,qty)

    def start(self, size, *, epoch=None, number=None):
        if number is None:
            self.highest+=1
            number=self.highest
        current=self.live.epoch if epoch is None else epoch
        self.emit(Act.START,number,current,size)
        return number

    def row(self, number, index, last, leg, *, foreign=False):
        self.emit(Act.ROW,number,index,int(last),self.g.leg(leg))
        if foreign:
            self.foreign_rows+=1

    def upload(self, legs, *, epoch=None, foreign=False):
        number=self.start(len(legs),epoch=epoch)
        if foreign:
            self.row(number-1,0,False,legs[0],foreign=True)
        for index, leg in enumerate(legs):
            self.row(number,index,index+1==len(legs),leg)
        return number

    def done(self, number, verdict, checked=0, code=0, reason=0, *, frozen=True, hold=None):
        word=concat((number,verdict,self.live.epoch,checked,code,reason),(16,4,32,self.g.l,5,3))
        self.verdicts[verdict]+=1
        self.emit(Act.DONE,word,self.rng.randrange(2,8) if hold is None else hold,
                  int(frozen),self.foreign_rows,self.foreign_decisions)

    def run_batch(self, number, legs, *, approve=True, halt=False, corrupt=False, foreign=False,
                  hold_ready=3, hold_decision=0):
        scratch=deepcopy(self.live)
        evaluated=[]
        for index, leg in enumerate(legs):
            result=scratch.transact(leg)
            if corrupt and index==0:
                self.emit(Act.BAD_RECEIPT)
                self.done(number,Verdict.BAD_RECEIPT,1)
                return Verdict.BAD_RECEIPT
            if result.decision.code!=Status.OK:
                self.done(number,Verdict.NATIVE_DENIED,index+1,result.decision.code,result.reason)
                return Verdict.NATIVE_DENIED
            evaluated.append(result)
        total=scratch.exposure(None)
        wire=concat((number,len(legs),scratch.epoch,*astuple(total)),
                    (16,self.g.l,32,self.g.t,self.g.t,self.g.c))
        self.emit(Act.PREPARED,wire,hold_ready)
        if hold_decision:
            self.emit(Act.HOLD,7,hold_decision)
        if foreign:
            self.emit(Act.DECISION,number-1,1,0)
            self.foreign_decisions+=1
        self.emit(Act.DECISION,number,int(approve),int(halt))
        if halt:
            self.live.halt()
            self.done(number,Verdict.HALTED,len(legs))
            return Verdict.HALTED
        if not approve:
            self.done(number,Verdict.ABORTED,len(legs))
            return Verdict.ABORTED
        self.live=scratch
        self.done(number,Verdict.COMMITTED,len(legs))
        for index, result in enumerate(evaluated):
            word=concat((number,index,int(index==len(legs)-1),self.g.receipt(result)),
                        (16,self.g.l,1,self.g.receipt_width))
            self.emit(Act.MEMBER,word,self.rng.randrange(1,7))
        return Verdict.COMMITTED

    def worked(self):
        self.reset()
        self.configure_all()
        a=Key(0,0,0)
        b=Key(self.p.accounts-1,self.p.instruments-1,1)
        self.control(Control(ControlOp.ROLL,1,epoch=22))
        self.use_caps(None,Caps(gross=120,usage=180))
        self.roundtrip(Operation.NEW,a,0,price=10,qty=10)
        self.roundtrip(Operation.FILL,a,0,price=12,qty=2,gen=1,event=1)
        trial=[self.leg(a,1,5,4),self.leg(b,2,11,5)]
        number=self.upload(trial,foreign=True)
        assert self.run_batch(number,trial)==Verdict.NATIVE_DENIED
        check=self.roundtrip(Operation.SNAPSHOT,a,1)
        assert check.account.turnover==24 and check.decision.generation==0
        cases=[self.leg(a,1,5,4),self.leg(b,2,5,2)]
        number=self.upload(cases)
        assert self.run_batch(number,cases,approve=False)==Verdict.ABORTED
        # Quiescence includes the receiver holding an earlier ordinary reply.
        old=self.roundtrip(Operation.SNAPSHOT,a,0,hold=True)
        number=self.upload(cases)
        self.emit(Act.HOLD,2,11)
        self.read_order(old)
        assert self.run_batch(number,cases,foreign=True,hold_ready=7,hold_decision=8)==Verdict.COMMITTED
        summary=self.control(Control(ControlOp.READ,1))
        assert astuple(summary.exposure)==(110,24,3)
        self.roundtrip(Operation.FILL,b,2,price=7,qty=1,gen=1,event=1)
        self.roundtrip(Operation.CANCEL,a,1,gen=1,event=1)
        self.roundtrip(Operation.CANCEL,b,2,gen=1,event=2)
        next_batch=[self.leg(b,1,2,4),self.leg(a,2,4,1)]
        assert self.run_batch(self.upload(next_batch),next_batch)==Verdict.COMMITTED
        order=self.roundtrip(Operation.SNAPSHOT,b,1)
        assert order.decision.generation==2 and order.firm.turnover==31

    def rejected(self):
        self.reset()
        self.configure_all()
        key=Key(0,0,0)
        leg=self.leg(key,0,4,6)
        number=self.start(1,number=0)
        self.done(number,Verdict.BAD_ID,frozen=False)
        number=self.start(0)
        self.done(number,Verdict.BAD_COUNT,frozen=False)
        number=self.start(2)
        self.row(number,0,True,leg)
        self.done(number,Verdict.BAD_ROW,frozen=False)
        number=self.start(1)
        self.control(Control(ControlOp.ROLL,1,epoch=21))
        self.row(number,0,True,leg)
        self.done(number,Verdict.STALE_EPOCH)
        self.run_batch(self.upload([leg]),[leg],corrupt=True)
        check=self.roundtrip(Operation.SNAPSHOT,key,0)
        assert check.decision.generation==0
        self.run_batch(self.upload([leg]),[leg],halt=True)
        rejected=self.roundtrip(Operation.NEW,key,0,price=4,qty=6)
        assert rejected.decision.code==Status.HALTED and rejected.decision.generation==0

    def interrupted_context(self):
        self.reset()
        self.configure_all()
        key=Key(0,0,0)
        first=self.roundtrip(Operation.NEW,key,0,price=6,qty=5)
        assert first.decision.code==Status.OK
        leg=self.leg(key,1,3,4)
        number=self.upload([leg])
        context_rows=2*(1 << (self.g.a+self.g.i+1))+2*self.p.slots+self.p.accounts+3
        self.emit(Act.HOLD,3,context_rows-2)
        self.emit(Act.HALT)
        self.live.halt()
        self.done(number,Verdict.HALTED)
        live=self.control(Control(ControlOp.READ,1))
        assert astuple(live.exposure)==(30,0,1)
        untouched=self.roundtrip(Operation.SNAPSHOT,key,1)
        assert untouched.decision.generation==0

    def randomize(self, trials):
        for i in range(trials):
            if i%10==0:
                self.reset()
                self.configure_all()
            if i%4==0:
                self.control(Control(ControlOp.ROLL,1,epoch=self.live.epoch+1))
            if i%2==0:
                self.use_caps(None,Caps(gross=self.rng.choice((None,self.p.max_notional,231,833)),
                                        count=self.rng.choice((1,self.p.slots))))
            previous=[(slot,item) for slot,item in self.live.gateway.orders.items() if item.live]
            for slot,item in previous:
                if self.rng.randrange(3)!=0:
                    self.roundtrip(Operation.CANCEL,item.key,slot,gen=item.generation,event=item.event+1)
            candidates=[
                self.leg(Key(self.rng.randrange(self.p.accounts),self.rng.randrange(self.p.instruments),
                             self.rng.randrange(2)),self.rng.randrange(self.p.slots),
                         self.rng.randrange(1,self.p.max_price+1),self.rng.randrange(1,self.p.max_qty+1))
                for _ in range(self.rng.randrange(1,self.g.legs+1))
            ]
            number=self.upload(candidates,foreign=i%7==0)
            self.run_batch(number,candidates,approve=i%5!=0,foreign=i%6==0)
            self.control(Control(ControlOp.READ,1))

    def save(self, path):
        self.emit(Act.COVERAGE)
        path.parent.mkdir(parents=True,exist_ok=True)
        path.write_text("\n".join(self.vectors)+"\n",encoding="ascii")
        print("Planned basket outcomes",", ".join(f"{v.name}={self.verdicts[v]}" for v in Verdict))


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("action",choices=("parameters","generate"))
    parser.add_argument("path",nargs="?",type=Path)
    parser.add_argument("--profile",choices=PROFILES,default="normal")
    parser.add_argument("--seed",type=int,default=38641)
    parser.add_argument("--trials",type=int,default=60)
    args=parser.parse_args()
    profile=PROFILES[args.profile]
    if args.action=="parameters":
        print(" ".join(f"-Ptb_risk_basket_gateway.{name}={value}" for name,value in profile.bench_parameters().items()))
        return
    if args.path is None or args.trials<0:
        parser.error("specify an output path and nonnegative trial count")
    campaign=Scenario(profile,args.seed)
    campaign.worked()
    campaign.rejected()
    campaign.interrupted_context()
    campaign.randomize(args.trials)
    campaign.save(args.path)


if __name__=="__main__":
    main()
