"""Build exact pin traces for feed commits and independent position queries."""

from argparse import ArgumentParser
from collections import Counter, deque
from pathlib import Path
from random import Random

from queue_position_model import (ADD, BEGIN, CANCEL, DELETE, END, EXECUTE, HEARTBEAT, REPLACE,
                                  SNAP_ADD, Geometry, Query, QueueTracker, Witness, lanes)


def demo(g):
    high_slots=g.slots>=4
    return {
        1:Witness(0,BEGIN,28,1),
        2:Witness(0,SNAP_ADD,29,1,0,price=7,quantity=8),
        **({3:Witness(0,SNAP_ADD,30,1,1,price=7,quantity=6)} if high_slots else {}),
        4:Witness(0,END,31 if high_slots else 30,1),
        **({
            8:Witness(0,ADD,0,1,2,price=7,quantity=5),
            11:Witness(0,CANCEL,1,1,0,quantity=3),
            15:Witness(0,EXECUTE,2,1,0,quantity=5),
            19:Witness(0,REPLACE,3,1,1,3,price=7,quantity=4),
            25:Witness(0,ADD,4,1,0,price=7,quantity=9),
            28:Witness(0,HEARTBEAT,7,1),
        } if high_slots else {
            8:Witness(0,CANCEL,31,1,0,quantity=3),
            11:Witness(0,EXECUTE,0,1,0,quantity=5),
            15:Witness(0,ADD,1,1,0,price=7,quantity=9),
            28:Witness(0,HEARTBEAT,7,1),
        }),
        32:Witness(0,BEGIN,30,2,ordered=True),
        33:Witness(0,SNAP_ADD,31,2,0,price=7,quantity=8),
        **({34:Witness(0,SNAP_ADD,0,2,1,price=7,quantity=6)} if high_slots else {}),
        35:Witness(0,END,1 if high_slots else 0,2),
        54:Witness(0,BEGIN,0,3,ordered=True),
        55:Witness(0,END,1,3),
        **{56+2*i:Witness(0,ADD,(2+2*i)%32,3,0,price=7,quantity=1) for i in range(16)},
        **{57+2*i:Witness(0,DELETE,(3+2*i)%32,3,0) for i in range(16)},
    }


def choose_event(g, tracker, rng):
    bank=rng.randrange(g.banks)
    book=tracker.books[bank]
    seq=(book.last+1)%32
    live=book.working()
    free=[i for i in range(g.slots) if i not in live and book.generations[i]!=(1<<g.gen)-1]
    if book.mode=="cold" or rng.randrange(32)==0:
        return Witness(bank,BEGIN,rng.randrange(32),(book.epoch+1)%8,ordered=bool(rng.randrange(2)))
    if book.mode=="snapshot":
        if free and rng.randrange(4):
            order=rng.choice(free)
            return Witness(bank,SNAP_ADD,seq,book.epoch,order,side=rng.randrange(2),
                           price=rng.choice((7,8,12)),quantity=rng.randint(1,55))
        return Witness(bank,END,seq,book.epoch)
    if rng.randrange(35)==0:
        return Witness(bank,HEARTBEAT,(seq+1)%32,book.epoch)
    if free and (not live or rng.randrange(3)==0):
        return Witness(bank,ADD,seq,book.epoch,rng.choice(free),side=rng.randrange(2),
                       price=rng.choice((7,8,12)),quantity=rng.randint(1,55))
    if not live:
        return Witness(bank,HEARTBEAT,seq,book.epoch)
    order=rng.choice(tuple(live))
    row=live[order]
    if free and rng.randrange(4)==0:
        return Witness(bank,REPLACE,seq,book.epoch,order,rng.choice(free),
                       price=rng.choice((7,8,12)),quantity=rng.randint(1,55))
    if row.leaves>1 and rng.randrange(4)==0:
        return Witness(bank,CANCEL,seq,book.epoch,order,quantity=rng.randint(1,row.leaves-1))
    if rng.randrange(4)==0:
        return Witness(bank,DELETE,seq,book.epoch,order)
    return Witness(bank,EXECUTE,seq,book.epoch,order,quantity=rng.randint(1,row.leaves))


def build(path,g,seed,cycles):
    rtl=QueueTracker(g)
    rng=Random(seed)
    actions=demo(g)
    queries=deque()
    counts=Counter()
    run=0x51
    directed_edges=106
    total=directed_edges+cycles
    directed_queries={6:(1,1,0),9:(2,1,0),12:(2,1,0),16:(1,1,0),20:(2,1,0),
                      21:(3,1,0),23:(0,1,0),26:(0,1,1),30:(0,1,0),
                      36:(0,1,0),39:(1,2,0),41:(g.slots,2,0),62:(0,3,0),90:(0,3,0)}
    with path.open("w") as handle:
        for edge in range(total):
            if edge<directed_edges:
                reset=edge==0
                action=actions.get(edge)
                ready=not 9<=edge<14
                if edge in directed_queries:
                    identity,epoch,generation=directed_queries[edge]
                    if identity<g.slots or edge==41:
                        queries.append(Query(0,run,epoch,identity,generation,edge))
            else:
                reset=edge%277==0
                if reset:
                    run=run%255+1
                    queries.clear()
                ready=edge%41>10 and rng.randrange(5)>0
                action=choose_event(g,rtl,rng) if not reset and rng.randrange(5)>0 else None
                if not queries and not reset and rng.randrange(5)>0:
                    bank=rng.randrange(g.banks) if rng.randrange(15) else g.banks
                    book=rtl.books[min(bank,g.banks-1)]
                    row=rng.randrange(g.slots) if rng.randrange(18) else g.slots
                    epoch=book.epoch ^ int(rng.randrange(13)==0)
                    gen=0 if rng.randrange(5) else rng.randrange(1<<g.gen)
                    queries.append(Query(bank,run ^ int(rng.randrange(17)==0),epoch,row,gen,edge%256))
            live=sum((1<<b) for b,book in enumerate(rtl.books) if book.mode=="live")
            epochs=[b.epoch for b in rtl.books]
            if edge>=directed_edges and rng.randrange(51)==0:
                live^=1
            query=queries[0] if queries else None
            raw_run=run if reset or edge%19 else run^1
            expect,change=rtl.edge(reset,raw_run,live,epochs,action,query,ready)
            words=(reset,raw_run,live,lanes(epochs,g.epoch),action is not None,
                   0 if action is None else action.wire(g),query is not None,
                   0 if query is None else query.wire(g),ready,*expect)
            handle.write(" ".join(f"{int(w):x}" for w in words)+"\n")
            if query and expect[0]:
                queries.popleft()
            counts.update(change)
    print(f"Queue oracle {g.banks} banks, {g.slots} IDs, {total} edges {dict(counts)}")


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("output",type=Path)
    parser.add_argument("--banks",type=int,default=2)
    parser.add_argument("--slots",type=int,default=5)
    parser.add_argument("--cycles",type=int,default=3650)
    parser.add_argument("--seed",type=int,default=50488)
    args=parser.parse_args()
    build(args.output,Geometry(banks=args.banks,slots=args.slots),args.seed,args.cycles)


if __name__=="__main__":
    main()
