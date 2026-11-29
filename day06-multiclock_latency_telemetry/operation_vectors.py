"""Deterministic and seeded multi-stage report reconstruction vectors."""

from argparse import ArgumentParser
from collections import Counter, deque
from dataclasses import replace
from pathlib import Path
from random import Random

from operation_model import Attribution, Geometry, HALF, MASK, Observation


def chain(g, tag, epoch, now, *, bad=False, excessive=False, size=5):
    origin=(now-55)&MASK
    result=[]
    for stage in range(g.stages):
        length=(size+stage)%7
        if bad and stage==1:
            origin=(origin-3)&MASK
        if excessive and stage==1:
            origin=(origin+11)&MASK
        end=(origin+length)&MASK
        result.append(Observation(stage,tag,epoch,origin,end,length,(end+3)&MASK))
        origin=(end+2)&MASK
    return result


def half_range_chain(g, now):
    # Each raw interval is individually legal. Their total is exactly half
    # the timestamp range, so the complete operation has ambiguous order.
    origin=(now-7-HALF)&MASK
    output=[]
    width,remainder=divmod(HALF,g.stages)
    for stage in range(g.stages):
        length=width+(remainder if stage+1==g.stages else 0)
        end=(origin+length)&MASK
        output.append(Observation(stage,0x61,3,origin,end,length,end))
        origin=end
    return output


def directed(g, edge):
    now=(edge-20)&MASK
    epoch=2 if edge<65 else 3
    sample=None
    first=chain(g,0x11,2,(1-20)&MASK,size=4)
    order=[g.stages-1,0,0,*range(1,g.stages-1)]
    if 1<=edge<=len(order):
        sample=first[order[edge-1]]
    if edge==9:
        sample=first[0]  # Closed identity while its terminal report is held.
    if edge in (23,24):
        sample=chain(g,0x22,2,(23-20)&MASK)[0]
        if edge==24:
            sample=replace(sample,start=(sample.start-1)&MASK,duration=sample.duration+1)
    if 39<=edge<39+g.stages:
        sample=chain(g,0x33,2,(39-20)&MASK,bad=True)[edge-39]
    if edge==61:
        sample=chain(g,0x44,2,(61-20)&MASK)[0]
    if edge==66:
        sample=chain(g,0x44,2,(61-20)&MASK)[1]
    if edge==68:
        sample=replace(chain(g,0x44,3,(68-20)&MASK)[0],reserved=1)
    if 70<=edge<70+g.stages:
        sample=chain(g,0x44,3,(70-20)&MASK)[edge-70]
    if edge==86:
        sample=chain(g,0x50,3,(86-20)&MASK)[0]
    if edge==89:
        sample=replace(chain(g,0x50,3,(89-20)&MASK)[1],native_status=4)
    if 126<=edge<126+g.stages:
        sample=chain(g,0x60,3,106,excessive=True)[edge-126]
    if 145<=edge<145+g.stages:
        sample=half_range_chain(g,125)[edge-145]
    if 161<=edge<161+g.stages:
        sample=chain(g,0x62,3,51,size=5)[edge-161]
    return edge==0,now,True,epoch,sample,not 4<=edge<16


def build(path,g,seed,cycles):
    rng=Random(seed)
    oracle=Attribution(g)
    reports=deque()
    stats=Counter()
    directed_edges=171
    real_edges=directed_edges+cycles
    with path.open("w") as out:
        for edge in range(real_edges):
            if edge<directed_edges:
                reset,now,active,epoch,sample,ready=directed(g,edge)
            else:
                reset=edge%319==0
                now=(edge-20)&MASK
                epoch=(edge//73)%(1<<g.epoch_w)
                active=edge%97<90
                ready=edge%57>23 and rng.randrange(5)>0
                if reset:
                    reports.clear()
                if not reset and (not reports or rng.randrange(9)==0):
                    tag=rng.choice((edge&0xffff,rng.randrange(0x61,0x75)))
                    origin_epoch=epoch if rng.randrange(12) else (epoch-1)% (1<<g.epoch_w)
                    operation=chain(g,tag,origin_epoch,now,bad=rng.randrange(5)==0,size=rng.randrange(7))
                    rng.shuffle(operation)
                    if rng.randrange(5)==0:
                        operation=operation[:1]
                    if rng.randrange(9)==0:
                        operation.insert(1,operation[0])
                    if rng.randrange(11)==0:
                        operation[0]=replace(operation[0],duration=operation[0].duration+2)
                    if rng.randrange(11)==0:
                        operation[0]=replace(operation[0],stage=g.stages)
                    reports.extend(operation)
                sample=reports.popleft() if reports and rng.randrange(9)!=0 else None
            expected,changes=oracle.cycle(reset,now,active,epoch,sample,ready)
            data=(reset,now,active,epoch,sample is not None,sample.epoch if sample else 0,
                  sample.payload() if sample else 0,ready,*expected)
            out.write(" ".join(f"{int(value):x}" for value in data)+"\n")
            stats.update(changes)
    print(f"Operation oracle stages={g.stages} depth={g.depth}: {real_edges} cycles {dict(stats)}")


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("out",type=Path)
    parser.add_argument("--stages",type=int,default=3)
    parser.add_argument("--depth",type=int,default=5)
    parser.add_argument("--cycles",type=int,default=3650)
    parser.add_argument("--seed",type=int,default=60313)
    args=parser.parse_args()
    build(args.out,Geometry(stages=args.stages,depth=args.depth),args.seed,args.cycles)


if __name__=="__main__":
    main()
