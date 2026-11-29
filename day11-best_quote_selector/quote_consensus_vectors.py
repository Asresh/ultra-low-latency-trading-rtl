"""Compare the native consensus pipe with an independent sorted-weight reference."""

from argparse import ArgumentParser
from dataclasses import dataclass, replace
from itertools import accumulate
from pathlib import Path
from random import Random

from quote_model import QuoteBook
from quote_schema import Command, Op, Profile, distance, values

PRICE_W, QTY_W, TIME_W, SEQ_W, TAG_W, WEIGHT_W = 10, 7, 6, 6, 16, 5
OK, BAD_KEY, BAD_AGE, BAD_FIELDS, EMPTY, NO_QUORUM = range(6)


@dataclass(frozen=True)
class Query:
    instrument: int
    tag: int
    policy: int
    age: int
    spread: int
    tolerance: int
    include: int
    weights: tuple
    count: int
    amount: int


def packed(record,widths):
    word=0
    for value,width in zip(record,widths):
        word=(word<<width)|(int(value)&((1<<width)-1))
    return word


def weighted_reference(book,query,tick):
    profile=book.profile
    order=[]
    mask=stale=one_sided=wide=inliers=count=inlier_weight=0
    total=lower=median=upper=0
    if query.instrument>=profile.instruments:
        status=BAD_KEY
    elif query.age>=profile.time_half:
        status=BAD_AGE
    elif not 1<=query.count<=profile.venues or query.amount==0:
        status=BAD_FIELDS
    else:
        for venue,weight in enumerate(query.weights):
            if not weight or (query.include>>venue)&1==0:
                continue
            row=book.status(query.instrument,venue)
            quote=row.quote
            if not row.enabled or quote is None:
                continue
            bit=1<<venue
            age=distance(tick,quote.tick,profile.time_w)
            if age>=profile.time_half or age>query.age:
                stale|=bit
            elif not (quote.bid_qty and quote.ask_qty):
                one_sided|=bit
            elif quote.ask_price-quote.bid_price>query.spread:
                wide|=bit
            else:
                order.append((quote.bid_price+quote.ask_price,venue,weight))
                mask|=bit
        total=sum(weight for _,_,weight in order)
        if total:
            order.sort()
            cumulative=list(accumulate(weight for _,_,weight in order))
            def percentile(numerator, denominator):
                lower_index=next(i for i,weight in enumerate(cumulative) if weight*denominator>=total*numerator)
                return order[lower_index][0]
            lower=percentile(1,4)
            median=percentile(1,2)
            upper=percentile(3,4)
            individually_qualified=[(venue,weight) for price,venue,weight in order
                                    if abs(price-median)<=query.tolerance]
            inliers=sum(1<<venue for venue,_ in individually_qualified)
            count=len(individually_qualified)
            inlier_weight=sum(weight for _,weight in individually_qualified)
        status=EMPTY if not total else NO_QUORUM if count<query.count or inlier_weight<query.amount else OK
    reference=median if status==OK else 0
    return (query.tag,query.policy,tick,status,mask,stale,one_sided,wide,inliers,
            count,total,inlier_weight,lower,median,upper,reference)


class TestTape:
    def __init__(self,instruments,venues,seed):
        self.book=QuoteBook(Profile(instruments,venues,PRICE_W,QTY_W,TIME_W,SEQ_W,TAG_W))
        self.random=Random(seed)
        self.ack=None
        self.pipe=[None,None,None]
        self.now=0
        self.id=0
        self.edges=[]
        self.results=self.handshakes=0
        self.cases=set()

    @property
    def profile(self):
        return self.book.profile

    def tag(self):
        self.id+=1
        return self.id

    def query(self,**changes):
        profile=self.profile
        query=Query(0,self.tag(),0x19,profile.time_half-1,20,8,profile.venue_mask,
                    (1,)*profile.venues,1,1)
        return replace(query,**changes)

    def clock(self,cmd=None,query=None,ready=True,ack_ready=True,advance=1,reset=False):
        p=self.profile
        self.now=(self.now+advance)%(1<<p.time_w)
        assign=cmd or Command()
        default_query=Query(0,0,0,0,0,0,0,(0,)*p.venues,0,0)
        q=query or default_query
        command_room=self.ack is None or ack_ready
        result_room=self.pipe[2] is None or ready
        rank_room=self.pipe[1] is None or result_room
        input_room=self.pipe[0] is None or rank_room
        weight_word=sum(weight<<(i*WEIGHT_W) for i,weight in enumerate(q.weights))
        total_w=WEIGHT_W+p.venue_w
        drive=packed((reset,self.now,cmd is not None,ack_ready,*values(assign),
                      query is not None,ready,q.instrument,q.tag,q.policy,q.age,q.spread,
                      q.tolerance,q.include,weight_word,q.count,q.amount),
                     (1,TIME_W,1,1,3,p.inst_w,p.venue_w,SEQ_W,PRICE_W,PRICE_W,QTY_W,QTY_W,TAG_W,
                      1,1,p.inst_w,TAG_W,16,TIME_W,PRICE_W,PRICE_W+1,p.venues,p.venues*WEIGHT_W,
                      p.venue_w,total_w))
        controls=packed((command_room,self.ack is not None,input_room,self.pipe[2] is not None),(1,1,1,1))
        reply=packed((self.ack.tag,self.ack.code),(TAG_W,4)) if self.ack else 0
        received=self.pipe[2]
        result=packed(received,(TAG_W,16,TIME_W,3,
                   *(p.venues,)*5,p.venue_w,total_w,total_w,*(PRICE_W+1,)*4)) if received else 0
        self.edges.append(f"{drive:x} {controls:x} {reply:x} {result:x}")
        if reset:
            self.book.reset()
            self.ack=None
            self.pipe=[None,None,None]
            return False,False
        if received is not None and ready:
            self.results+=1
            self.cases.add(received[3])
        self.handshakes+=self.ack is not None and ack_ready
        if result_room:
            self.pipe[2]=self.pipe[1]
        if rank_room:
            self.pipe[1]=self.pipe[0]
        if input_room:
            self.pipe[0]=weighted_reference(self.book,query,self.now) if query else None
        if command_room:
            self.ack=self.book.apply(cmd,self.now) if cmd else None
        return command_room,input_room

    def quote(self,venue,bid,ask,seq=1,query=None):
        cmd=Command.replace(0,venue,seq,bid,ask,tag=self.tag())
        assert self.clock(cmd,query)==(True,True)

    def directed(self):
        p=self.profile
        self.clock(reset=True)
        self.clock(query=self.query())
        self.quote(0,(100,3),(104,5))
        if p.venues>=2:
            self.quote(1,(101,7),(105,9))
        if p.venues>=3:
            self.quote(2,(160,5),(164,7))
        if p.venues>=4:
            self.quote(3,(88,6),(0,0))
        if p.venues>=5:
            self.quote(4,(50,2),(200,2))
        self.clock(query=self.query(instrument=p.instruments))
        self.clock(query=self.query(age=p.time_half))
        self.clock(query=self.query(count=0))
        self.clock(query=self.query(amount=63,tolerance=0))
        weights=tuple((3 if venue<2 else 1) for venue in range(p.venues))
        self.clock(query=self.query(weights=weights,policy=0x31,tag=0x55,tolerance=2))
        for _ in range(4):
            self.clock()
        self.clock(query=self.query(weights=weights,policy=0x38,tag=0x56,tolerance=2),ready=False)
        self.clock(query=self.query(weights=weights,policy=0x3a,tag=0x57,tolerance=0),ready=False)
        update=Command.replace(0,0,2,(200,2),(207,5),tag=self.tag())
        self.clock(update,self.query(weights=weights,policy=0x3b,tag=0x58),ready=False)
        held=self.query(weights=weights,policy=0x4f,tag=0x59,tolerance=0,amount=5)
        for _ in range(4):
            assert not self.clock(query=held,ready=False)[1]
        assert self.clock(query=held,ready=True)[1]
        for _ in range(4):
            self.clock(advance=8)
        self.clock(query=self.query(age=0))
        self.quote(0,(p.price_max,5),(p.price_max,2),3)
        self.clock(query=self.query(spread=0,tolerance=0))
        self.clock(Command.venue_enabled(0,0,False,tag=self.tag()),self.query())
        self.clock(query=self.query())
        for _ in range(4):
            self.clock()

    def command(self):
        rng,p=self.random,self.profile
        instrument=rng.randrange(p.instruments)
        venue=rng.randrange(p.venues)
        last=self.book.status(instrument,venue).last_sequence
        seq=(0 if last is None else last+1)%(1<<SEQ_W)
        chance=rng.randrange(10)
        if chance==0:
            return Command.venue_enabled(instrument,venue,bool(rng.randrange(2)),tag=self.tag())
        if chance==1:
            return Command.withdraw(instrument,venue,seq,tag=self.tag())
        bid=rng.randint(1,p.price_max-32)
        ask=bid+rng.randrange(32)
        bid_quantity=rng.randint(1,120)
        ask_quantity=rng.randint(1,120)
        if chance==2:
            ask=ask_quantity=0
        return Command.replace(instrument,venue,seq,(bid,bid_quantity),(ask,ask_quantity),tag=self.tag())

    def exercise(self,cycles):
        rng,p=self.random,self.profile
        cmd=q=None
        for cycle in range(cycles):
            if cycle and cycle%419==0:
                self.clock(reset=True)
                cmd=q=None
            if cmd is None and rng.randrange(6):
                cmd=self.command()
            if q is None and rng.randrange(7):
                q=self.query(instrument=rng.randrange(p.instruments),policy=rng.getrandbits(16),
                             weights=tuple(rng.randrange(8) for _ in range(p.venues)),
                             age=rng.randrange(32),spread=rng.randrange(34),tolerance=rng.randrange(256),
                             include=rng.getrandbits(p.venues),count=rng.randint(1,p.venues),
                             amount=rng.randrange(1,14))
            sent_cmd,sent_query=self.clock(cmd,q,ready=rng.randrange(4)>0,
                                           ack_ready=rng.randrange(4)>0,advance=rng.randrange(3))
            if sent_cmd:
                cmd=None
            if sent_query:
                q=None
        self.clock(cmd,q)
        for _ in range(4):
            self.clock()


def main():
    p=ArgumentParser(description=__doc__)
    p.add_argument("path",type=Path)
    p.add_argument("--instruments",type=int,required=True)
    p.add_argument("--venues",type=int,required=True)
    p.add_argument("--seed",type=int,default=73217)
    p.add_argument("--cycles",type=int,default=1600)
    args=p.parse_args()
    tape=TestTape(args.instruments,args.venues,args.seed)
    tape.directed()
    tape.exercise(args.cycles)
    if tape.cases!=set(range(6)):
        raise AssertionError(tape.cases)
    args.path.write_text("\n".join(tape.edges)+"\n")
    print(f"Consensus oracle: {len(tape.edges)} clocks, {tape.handshakes} quotes, "
          f"{tape.results} tagged results")


if __name__=="__main__":
    main()
