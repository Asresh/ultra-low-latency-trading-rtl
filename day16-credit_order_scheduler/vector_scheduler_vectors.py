"""Generate end-to-end class head, credit, lease and progress traces."""

from argparse import ArgumentParser
from collections import Counter, deque
from pathlib import Path
from random import Random

from vector_credit_model import Progress
from vector_scheduler_model import Geometry, Order, Scheduler, lanes, return_wire


def directed(edge,g,offered,returns):
    if edge==1:
        offered[0].append(Order(2,18,0x10,0x9000))
    if edge==2:
        offered[0].append(Order(1,10,0x11,0x9001))
        offered[min(1,g.lanes-1)].append(Order(1,4,0x12,0x9002))
    if edge==4:
        returns.append(Progress(0,13,1,2,0,7,0x5a))
    if edge==8:
        returns.append(Progress(0,13,1,2,0,7,0x5b))
    if edge==12:
        returns.append(Progress(0,13,1,3,2,18,0x5c))
    if edge==15:
        offered[0].append(Order(6,3,0x13,0x9003))
    if edge==17 and g.slots>1 and g.lanes>1:
        returns.append(Progress(1,13,1,3,1,4,0x5d))
    if edge==26:
        offered[0].append(Order(1,5,0x14,0x9004))
    if edge==30:
        offered[0].append(Order(1,6,0x15,0x9005))
        returns.append(Progress(0,13,1,3,1,6,0x5e))
    if edge==36:
        returns.append(Progress(0,14,1,3,1,6,0x5f))
    return edge in (0,25,29),not 2<=edge<8,not 5<=edge<7


def return_event(g,sim,rng,edge):
    if not sim.ledger.live or rng.randrange(12)==0:
        return Progress(rng.randrange(g.slots+1),sim.run ^ 1,1,3,1,1,edge & 0xffff)
    slot=rng.choice(tuple(sim.ledger.live))
    row=sim.ledger.live[slot]
    choose=rng.randrange(6)
    mask=(1,2,3,3,3,3)[choose]
    d=row.request.descriptors if mask&1 else 0
    b=row.request.size if mask&2 else 0
    if choose==4:
        d=rng.randrange(d+1)
        b=rng.randrange(b+1)
    elif choose==5 and rng.randrange(3)==0:
        b+=1
    return Progress(slot,row.request.run,row.generation,mask,d,b,edge & 0xffff)


def build(path,g,cases,seed):
    sim=Scheduler(g)
    rng=Random(seed)
    pending=[deque() for _ in range(g.lanes)]
    returns=deque()
    stats=Counter()
    run=13
    edges=60+cases
    with path.open("w") as out:
        for edge in range(edges):
            if edge<60:
                reset,g_ready,a_ready=directed(edge,g,pending,returns)
                if edge==25:
                    run=0
                if edge==29:
                    run=14
            else:
                reset=edge%283==0
                if reset:
                    run=run%31+1
                    for queue in pending:
                        queue.clear()
                    returns.clear()
                g_ready=edge%71>18 and rng.randrange(7)!=0
                a_ready=rng.randrange(5)>1
                if not reset:
                    for lane,queue in enumerate(pending):
                        if not queue and rng.randrange(4)>0:
                            cap_d,cap_b=g.local
                            desc=rng.randint(1,cap_d) if rng.randrange(8) else rng.randrange(8)
                            size=rng.randint(1,cap_b) if rng.randrange(7) else rng.randrange(24)
                            queue.append(Order(desc,size,(edge*7+lane)&0xffff,rng.getrandbits(g.payload_w)))
                    if not returns and rng.randrange(10)>1:
                        returns.append(return_event(g,sim,rng,edge))
            offers=[lane[0] if lane else None for lane in pending]
            ret=returns[0] if returns else None
            now_run=run if reset or edge%13 else run^1
            expected,changes=sim.cycle(reset,now_run,offers,g_ready,ret,a_ready)
            offer_mask=sum(1<<lane for lane,o in enumerate(offers) if o is not None)
            width=g.dw+g.bw+16+g.payload_w
            fields=(reset,now_run,offer_mask,lanes((o.wire(g) if o else 0 for o in offers),width),
                    g_ready,ret is not None,return_wire(ret,g) if ret else 0,a_ready,*expected)
            out.write(" ".join(f"{int(value):x}" for value in fields)+"\n")
            for lane,o in enumerate(offers):
                if o is not None and expected[0] & (1<<lane):
                    pending[lane].popleft()
            if ret and expected[4]:
                returns.popleft()
            stats.update(changes)
    print(f"Vector scheduler {g.lanes} lanes/{g.depth} FIFO/{g.slots} leases, {edges} cycles {dict(stats)}")


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("out",type=Path)
    parser.add_argument("--lanes",type=int,default=3)
    parser.add_argument("--depth",type=int,default=3)
    parser.add_argument("--slots",type=int,default=4)
    parser.add_argument("--cycles",type=int,default=3700)
    parser.add_argument("--seed",type=int,default=16093)
    args=parser.parse_args()
    build(args.out,Geometry(args.lanes,args.depth,args.slots),args.cycles,args.seed)


if __name__=="__main__":
    main()
