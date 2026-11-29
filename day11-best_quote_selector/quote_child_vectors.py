"""Generate deterministic and seeded pin-exact child-coordinator workloads."""

from argparse import ArgumentParser
from collections import Counter
from dataclasses import replace
from pathlib import Path
from random import Random

from quote_child_model import Child, Coordinator, Geometry, Grant, Operation, Phase, Proof


def directed(g):
    v0, v1, v2 = 0,min(1,g.venues-1),min(2,g.venues-1)
    both = Child(v0,10),Child(v1,7) if v0!=v1 else None
    plans = tuple(child for child in both if child is not None)
    next_children = (Child(v1,4),Child(v2,8)) if v1!=v2 else (Child(v1,4),)
    planned = Grant(0x11,0,1,0,1,6,4,plans)
    second = Grant(0x12,1,1,1,0,12,3,next_children)
    run = 0x42
    lanes = (1<<g.venues)-1
    e = lambda *args: Proof(run,*args)
    yield True,run,0,None,0,None,False,False
    yield False,run,1,planned,lanes^1,None,True,False
    yield False,0x71,2,None,lanes if v0==v1 else lanes^1,None,True,False
    yield False,run,3,second,lanes^1,e(0,1,v1,1,Operation.UPDATE,3),True,False
    ambiguous = e(0,1,v1,2,Operation.UNKNOWN,3)
    yield False,run,4,None,lanes^1,ambiguous,True,False
    yield False,run,5,None,lanes^1,ambiguous,False,False
    yield False,run,6,None,lanes^1,ambiguous,True,False
    yield False,run,7,None,lanes^1,e(0,1,v1,3,Operation.CLOSE,5),True,False
    yield False,run,8,None,lanes^1,e(0,1,v1,4,Operation.CLOSE,4),True,False
    yield False,run,9,None,lanes^1,e(1,1,v1,1,Operation.NO_WIRE,0),True,False
    yield False,run,10,None,lanes^1,e(1,1,v2,1,Operation.CLOSE,6),True,True
    yield False,run,11,None,lanes,None,True,True
    yield False,run,12,planned,lanes,None,True,True
    yield False,run,13,replace(planned,qualified=False),lanes,None,True,True
    malformed=replace(planned,generation=2,send=0)
    yield False,run,14,malformed,lanes,None,True,True
    yield False,run,15,replace(malformed,qualified=False),lanes,None,True,True
    yield False,run,16,replace(planned,generation=2,children=(Child(v0,5),)),lanes,None,True,True
    yield False,run,17,None,lanes,None,True,True
    yield False,run,18,None,lanes,e(0,2,v0,1,Operation.UPDATE,12),True,True
    yield False,run,19,None,lanes,e(0,2,v0,2,Operation.CLOSE,4),True,True
    yield False,run,20,None,lanes,e(0,2,v0,1,Operation.UPDATE,1),True,True
    yield False,run,21,None,lanes,None,True,True


def choose_grant(g, oracle, rng, edge):
    slot=rng.randrange(g.slots)
    generation=oracle.seen[slot]+1
    nsides=list(range(g.venues))
    rng.shuffle(nsides)
    children=tuple(Child(v,rng.randint(1,35),rng.randint(1,300),rng.randrange(16),
                         rng.randrange(32),rng.randrange(128))
                   for v in nsides[:rng.randint(1,g.venues)])
    if rng.randrange(30)==0:
        children=(replace(children[0],quantity=0),)
    if rng.randrange(17)==0:
        generation=oracle.seen[slot]
    return Grant(edge%256,slot,generation%32,rng.randrange(g.instruments),rng.randrange(2),
                 rng.randint(4,24),rng.randint(3,15),children,rng.randrange(16)!=0)


def choose_proof(g, oracle, rng):
    targets = [(bundle,venue,ticket) for bundle in oracle.rows if bundle is not None
               for venue,ticket in bundle.children.items()]
    if not targets or rng.randrange(12)==0:
        return Proof(oracle.run ^ 1,0,1,0,1,Operation.CLOSE,0)
    active = [item for item in targets if item[2].phase in (Phase.SENT,Phase.UNCERTAIN)]
    bundle,venue,ticket=rng.choice(active if active and rng.randrange(6) else targets)
    previous=ticket.proof
    if previous and rng.randrange(6)==0:
        return previous
    serial=1 if previous is None else previous.serial+1
    operation=rng.choice((Operation.UPDATE,Operation.CLOSE,Operation.CLOSE,
                          Operation.CLOSE,Operation.NO_WIRE,Operation.UNKNOWN))
    if operation==Operation.NO_WIRE and ticket.filled:
        operation=Operation.CLOSE
    filled=0 if operation==Operation.NO_WIRE else rng.randint(ticket.filled,ticket.child.quantity)
    return Proof(oracle.run,bundle.grant.slot,bundle.grant.generation,venue,serial%32,operation,filled)


def build(output,g,seed,cycles):
    oracle=Coordinator(g)
    rng=Random(seed)
    script=list(directed(g))
    stats=Counter()
    now=run=0
    grant=proof=None
    waiting=0
    with output.open("w") as handle:
        for edge in range(len(script)+cycles):
            if edge<len(script):
                reset,run,now,grant,readies,proof,ack_ready,parent_ready=script[edge]
            else:
                reset=edge%191==0
                if reset:
                    run=(run+1)%255+1
                    grant=proof=None
                    waiting=0
                now=(now+rng.choice((0,1,1,1,2)))%128
                if not reset and grant is None and rng.randrange(4)==0:
                    grant=choose_grant(g,oracle,rng,edge)
                if grant is not None and waiting==6:
                    grant=replace(grant,qualified=False)
                if not reset and proof is None and rng.randrange(4)!=0:
                    proof=choose_proof(g,oracle,rng)
                readies=sum((1<<v) for v in range(g.venues) if rng.randrange(7)>1)
                ack_ready=rng.randrange(7)>1
                parent_ready=edge%29<15 and rng.randrange(5)>1

            expect,changes=oracle.cycle(reset,run,now,grant,readies,proof,ack_ready,parent_ready)
            row=(reset,run,now,grant is not None,grant.wire(g) if grant is not None else 0,readies,
                 proof is not None,proof.wire(g) if proof is not None else 0,ack_ready,parent_ready,*expect)
            handle.write(" ".join(f"{int(x):x}" for x in row)+"\n")
            for key,value in changes.items():
                if key in ("evidence","admit","blocked"):
                    if value is not None:
                        stats[f"{key}-{value}"]+=1
                else:
                    stats[key]+=value
            if expect[0]:
                grant=None
                waiting=0
            elif grant is not None:
                waiting+=1
            if expect[5]:
                proof=None
    print(f"Child oracle venues={g.venues} depth={g.bundles}, {len(script)+cycles} cycles: {dict(stats)}")


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("output",type=Path)
    parser.add_argument("--venues",type=int,default=3)
    parser.add_argument("--bundles",type=int,default=3)
    parser.add_argument("--cycles",type=int,default=3700)
    parser.add_argument("--seed",type=int,default=11431)
    args=parser.parse_args()
    build(args.output,Geometry(venues=args.venues,bundles=args.bundles),args.seed,args.cycles)


if __name__=="__main__":
    main()
