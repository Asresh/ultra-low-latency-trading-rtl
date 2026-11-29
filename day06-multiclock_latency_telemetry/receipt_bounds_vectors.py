"""Independent modular-time oracle and binary pin tapes for receipt brackets."""
from collections import deque
from dataclasses import dataclass
from pathlib import Path
import argparse
import random


MASK = (1 << 64)-1
BOUND_MASK = (1 << 65)-1
ON_TIME,LATE,UNRESOLVED,MISSING,BAD_TIME,FENCED = range(6)


@dataclass(frozen=True)
class Endpoint:
    epoch: int
    ending: bool
    event_class: int
    tag: int
    probe: int
    sample: int

    def bits(self):
        return (self.epoch << 120 | self.ending << 96 | self.event_class << 88 |
                self.tag << 72 | self.probe << 64 | self.sample)

    def key(self):
        return self.ending,self.event_class,self.tag,self.probe,self.sample


@dataclass(frozen=True)
class Match:
    start: Endpoint
    stop: Endpoint
    produced: int
    status: int = 1
    reserved: int = 0
    skew: int = 0

    def bits(self):
        duration = (self.stop.sample-self.start.sample+self.skew)% (1 << 64)
        return (self.status << 317 | self.start.event_class << 309 | self.start.tag << 293 |
                self.start.probe << 285 | self.stop.probe << 277 | self.reserved << 256 |
                self.start.sample << 192 | self.stop.sample << 128 | duration << 64 | self.produced)


def unwrap(tick, ceiling):
    return tick if tick <= ceiling else tick-(1 << 64)


class Oracle:
    def __init__(self, depth, ceiling):
        self.depth,self.ceiling=depth,ceiling
        self.reset()

    def reset(self):
        self.history=deque(maxlen=self.depth)
        self.epoch=0
        self.slot=None
        self.seen=self.queued=self.lost=0

    def result(self, match, epoch, now, deadline, active):
        def age(tick):
            return now-unwrap(tick,now)

        start,stop=match.start.sample,match.stop.sample
        sa,ea,pa=map(age,(start,stop,match.produced))
        result=(FENCED,0,0,0,0,0)
        if not active or epoch!=self.epoch:
            return result
        delta=(stop-start)&MASK
        if (match.reserved or match.skew or delta >= 1<<63 or
                max(sa,ea)>self.ceiling or pa>ea):
            return BAD_TIME,0,0,0,0,0

        matches = {}
        for endpoint,receipt in self.history:
            if endpoint.key() == match.start.key() and age(receipt) <= sa:
                matches["start"]=receipt
            if endpoint.key() == match.stop.key() and age(receipt) <= ea:
                matches["stop"]=receipt
        found=int("start" in matches)+2*int("stop" in matches)
        start_receipt=matches.get("start",0)
        stop_receipt=matches.get("stop",0)
        if found != 3:
            return MISSING,found,start_receipt,stop_receipt,0,0
        lower=unwrap(stop,now)-unwrap(start_receipt,now)
        upper=unwrap(stop_receipt,now)-unwrap(start,now)
        reason = ON_TIME if upper<=deadline else LATE if lower>deadline else UNRESOLVED
        return reason,found,start_receipt,stop_receipt,lower & BOUND_MASK,upper & BOUND_MASK

    def cycle(self, tick, *, active=True, epoch=0, observation=None, match=None,
              deadline=7, ready=True, rst=False, epoch_mismatch=False):
        if rst:
            self.reset()
            return (0,)*11
        old=self.slot
        if match and match.status==1:
            self.seen+=1
            if old is None or ready:
                self.queued+=1
                candidate_epoch=(epoch+1)&255 if epoch_mismatch else epoch
                disposition=self.result(match,candidate_epoch,tick,deadline,
                                        active and candidate_epoch==epoch)
                self.slot=(*disposition[:2],candidate_epoch,match.bits(),tick,deadline,*disposition[2:])
            else:
                self.lost+=1
        elif ready:
            self.slot=None

        if not active or epoch != self.epoch:
            self.history.clear()
        self.epoch=epoch
        if (active and observation and observation.epoch==epoch and
                tick-unwrap(observation.sample,tick)<=self.ceiling):
            self.history.append((observation,tick))
        return bool(old),*(old or (0,)*10)


def generate(depth, age_limit, seed, count):
    rng=random.Random(seed)
    oracle=Oracle(depth,age_limit)
    now=MASK-13
    epoch=0

    def step(*, observation=None, match=None, deadline=7, ready=True,
             active=True,rst=False,mismatch=False,delta=1):
        nonlocal now
        now=(now+delta)&MASK
        counters=(oracle.seen,oracle.queued,oracle.lost)
        expected=oracle.cycle(now,active=active,epoch=epoch,observation=observation,match=match,
                              deadline=deadline,ready=ready,rst=rst,epoch_mismatch=mismatch)
        input_epoch=(epoch+1)&255 if mismatch else epoch
        row=(rst,now,active,epoch,observation is not None,observation.bits() if observation else 0,
             match is not None,input_epoch,match.bits() if match else 0,deadline,ready)
        if rst:
            expected=(0,)*11
        return " ".join(f"{field:x}" for field in (*row,*expected,*counters))

    yield step(rst=True)
    start=Endpoint(epoch,False,2,78,3,(now-2)&MASK)
    stop=Endpoint(epoch,True,2,78,4,(now+2)&MASK)
    yield step(observation=start)
    yield step(observation=start)  # later receipt for identical sampled tick
    yield step(observation=stop,delta=5)
    packet=Match(start,stop,now)
    yield step(match=packet,deadline=40)
    yield step(match=packet,deadline=0,ready=False)
    yield step(match=packet,deadline=3)
    yield step()
    epoch=1
    yield step(match=packet)
    packet=Match(start,stop,now)
    yield step(match=packet)
    yield step(match=Match(start,stop,now,skew=1))
    yield step()
    new_start=Endpoint(epoch,False,1,93,2,(now-3)&MASK)
    yield step(observation=new_start)
    new_stop=Endpoint(epoch,True,1,93,3,(now+5)&MASK)
    yield step(observation=new_stop,delta=10)
    yield step(match=Match(new_start,new_stop,now),deadline=0)
    yield step(match=Match(new_start,new_stop,now),deadline=5)
    yield step()

    now=MASK-6
    epoch=0
    yield step(rst=True)
    before_wrap=Endpoint(epoch,False,1,146,0,(now-2)&MASK)
    after_wrap=Endpoint(epoch,True,1,146,2,MASK-1)
    yield step(observation=before_wrap,delta=7)
    yield step(observation=after_wrap,delta=2)
    yield step(match=Match(before_wrap,after_wrap,now),deadline=1)
    yield step()

    candidates=[]
    for cycle in range(count):
        if cycle and cycle%229==0:
            yield step(rst=True)
            candidates.clear()
        if rng.randrange(173)==0:
            epoch=(epoch+1)&255
        if rng.randrange(2):
            tag=rng.randrange(16)
            source=Endpoint(epoch,False,rng.randrange(4),tag,rng.randrange(4),(now-rng.randrange(8))&MASK)
            yield step(observation=source,ready=bool(rng.randrange(3)))
            target=Endpoint(epoch,True,source.event_class,tag,rng.randrange(4),(now-rng.randrange(4))&MASK)
            yield step(observation=target,ready=bool(rng.randrange(3)))
            candidates.append(Match(source,target,now))
        else:
            pick=rng.choice(candidates[-16:]) if candidates else None
            yield step(match=pick,deadline=rng.randrange(24),ready=bool(rng.randrange(5)),
                       active=rng.randrange(131)!=0,mismatch=rng.randrange(101)==0)
    yield step()


if __name__ == "__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output",type=Path)
    parser.add_argument("--address",type=int,default=2)
    parser.add_argument("--age",type=int,default=63)
    parser.add_argument("--seed",type=int,default=6138)
    parser.add_argument("--cycles",type=int,default=2100)
    args=parser.parse_args()
    data=list(generate(1<<args.address,args.age,args.seed,args.cycles))
    args.output.write_text("\n".join(data)+"\n",encoding="ascii")
    print(f"Receipt-bound oracle wrote {len(data)} pin edges, depth {1<<args.address}")
