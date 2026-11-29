"""Directed and seeded exact-evidence stream coverage."""

from argparse import ArgumentParser
from collections import Counter, deque
from pathlib import Path
from random import Random

from evidence_sequence_model import Attach, Evidence, Gate, Geometry, command_word, expected_words, input_word, pack


def directed(edge,model,changes,queued):
    if edge==1:
        changes.append(Attach(0,0,0,1,10,0x41))
    if edge==2:
        queued[0].append(Evidence(0,1,10,0x55aa))
    if edge==3:
        changes.append(Attach(0,1,0,1,30,0x42))
    if edge==4:
        changes.append(Attach(0,0,1,2,10,0x43))
        queued[1].append(Evidence(0,1,30,0x55aa))
    if edge==7:
        queued[0].append(Evidence(0,1,11,0x9bcd))
    if edge==13:
        queued[0].append(Evidence(0,1,11,0x9bce))
        queued[1].append(Evidence(0,1,31,0x9bcd))
    if edge==15:
        queued[0].append(Evidence(0,1,12,0x33))
    if edge==18:
        changes.append(Attach(0,0,1,2,12,0x44))
    if edge==21:
        changes.append(Attach(0,0,1,2,11,0x45))
    if edge==23:
        queued[0].append(Evidence(0,1,11,0x9bcd))
        queued[0].append(Evidence(0,2,11,0x9bcd))
    if edge==27:
        queued[0].append(Evidence(0,2,11,0x9bcd))
    if edge==30:
        queued[0].append(Evidence(0,2,0,0x44))
    if edge==32:
        queued[0].append(Evidence(0,2,14,0xf0))
    if edge==35:
        changes.append(Attach(0,0,2,3,12,0x46))
    if edge==37:
        queued[0].append(Evidence(0,3,12,0x10e))
    if edge==40:
        queued[0].append(Evidence(model.g.namespaces,3,12,0x3))
    if edge==44:
        changes.append(Attach(0,1,1,2,(1<<model.g.sw)-1,0x47))
    if edge==47 and model.g.namespaces>1:
        changes.append(Attach(1,0,0,1,(1<<model.g.sw)-2,0x48))
    if edge==49 and model.g.namespaces>1:
        queued[0].append(Evidence(1,1,(1<<model.g.sw)-2,0x51))
    if edge==52 and model.g.namespaces>1:
        queued[0].append(Evidence(1,1,(1<<model.g.sw)-1,0x52))
    return edge not in (18,19),3 if edge not in (25,26) else 2,3 if edge>=8 else 2


def random_attach(model,rng,tag):
    g = model.g
    ns=rng.randrange(g.namespaces+int(rng.randrange(12)==0))
    lane=rng.randrange(2)
    stream=model.stream(ns,lane)
    if stream is None:
        return Attach(ns,lane,0,1,0,tag)
    current=stream.generation
    new_generation=min(current+1,(1<<g.gw)-1)
    start=stream.next
    if stream.generation==0:
        start=rng.randrange(30)
    elif rng.randrange(2) and stream.records:
        start=rng.choice(tuple(stream.records))
    if rng.randrange(9)==0:
        current ^= 1
    return Attach(ns,lane,current,new_generation,start,tag)


def random_record(model,rng,lane):
    g=model.g
    ns=rng.randrange(g.namespaces)
    stream=model.stream(ns,lane)
    ordinal=stream.socket
    data=rng.getrandbits(163)
    disposition=rng.randrange(14)
    if disposition in (3,4,5) and stream.records:
        ordinal=rng.choice(tuple(stream.records))
        data=stream.records[ordinal] ^ int(disposition==3)
    elif ordinal in stream.records:
        data=stream.records[ordinal]
    if disposition==7:
        ordinal=min(ordinal+1,(1<<g.sw)-1)
    generation=stream.generation if disposition!=8 else stream.generation^1
    return Evidence(ns,generation,ordinal,data)


def generate(path,g,count,seed):
    model,rng,stats=Gate(g),Random(seed),Counter()
    changes=deque()
    queued=[deque(),deque()]
    with path.open("w") as out:
        for edge in range(65+count):
            reset=edge==0 or edge>65 and edge%431==0
            if reset:
                changes.clear()
                for line in queued:
                    line.clear()
                ctl_ready,report_ready,output_ready=False,0,0
            elif edge<65:
                ctl_ready,report_ready,output_ready=directed(edge,model,changes,queued)
            else:
                if not changes and rng.randrange(4)==0:
                    changes.append(random_attach(model,rng,edge))
                for lane in range(2):
                    if not queued[lane] and rng.randrange(5):
                        queued[lane].append(random_record(model,rng,lane))
                ctl_ready=rng.randrange(4)!=0
                report_ready=sum(1<<lane for lane in range(2) if rng.randrange(5)>1)
                output_ready=sum(1<<lane for lane in range(2) if rng.randrange(5)>1 and (edge+lane*9)%34>=10)
            c=changes[0] if changes else None
            records=[q[0] if q else None for q in queued]
            pins,notes=model.cycle(reset,c,ctl_ready,records,report_ready,output_ready)
            if c and pins[3]:
                changes.popleft()
            for lane in range(2):
                if records[lane] and pins[0] & (1<<lane):
                    queued[lane].popleft()
            fields=(reset,c is not None,command_word(c,g),ctl_ready,
                    sum(1<<lane for lane,row in enumerate(records) if row),
                    pack((input_word(row,g) for row in records),g.nw+g.gw+g.sw+163),
                    report_ready,output_ready,*expected_words(pins,g))
            out.write(" ".join(f"{int(value):x}" for value in fields)+"\n")
            stats.update(notes)
    print(f"Evidence {g.namespaces} namespaces/depth {g.depth}, {65+count} cycles {dict(stats)}")


def main():
    p=ArgumentParser(description=__doc__)
    p.add_argument("out",type=Path)
    p.add_argument("--namespaces",type=int,default=3)
    p.add_argument("--depth",type=int,default=4)
    p.add_argument("--cycles",type=int,default=3750)
    p.add_argument("--seed",type=int,default=17143)
    args=p.parse_args()
    generate(args.out,Geometry(args.namespaces,args.depth),args.cycles,args.seed)


if __name__=="__main__":
    main()
