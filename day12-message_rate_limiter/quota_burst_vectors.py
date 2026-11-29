"""Generate staged burst workloads using the independent rolling quota ledger."""

from argparse import ArgumentParser
from pathlib import Path
from random import Random

from sliding_quota_model import Admission, Ledger, Request, RowWrite


def build(destination, sessions, depth, seed, random_groups):
    rng=Random(seed)
    ledger=Ledger(sessions,8,65535,63)
    maximum=63
    events=[]
    tag=0
    groups,delivered=0,0

    def write(op,*values):
        events.append(" ".join(f"{int(n):x}" for n in
                               (op,*values,*((0,)*(8-len(values))))))

    def cfg(private,session,window,limit):
        current=ledger.epoch
        verdict,result=ledger.configure(RowWrite(private,session,bool(window),window,limit,current))
        assert verdict==0 and result==current+1
        write(0,private,session,bool(window),window,limit,current)

    def header(session,tick,count):
        nonlocal tag
        tag+=1
        write(1,tag,session,tick,count)
        return tag

    def data_row(data,cost,last,alternate=None):
        write(2,tag if alternate is None else alternate,cost,last,data)

    def finish(status,transferred,total,retry=None,epoch=None):
        nonlocal groups
        groups+=1
        write(5,tag,status,transferred,ledger.epoch if epoch is None else epoch,
              retry is not None,retry or 0,total,rng.randrange(0,5))

    def group(session,tick,costs,change_limit=False):
        nonlocal delivered
        header(session,tick,len(costs))
        data=[rng.randrange(1 << 24) for _ in costs]
        for i,(raw,cost) in enumerate(zip(data,costs)):
            data_row(raw,cost,i+1==len(costs))
        total=sum(costs)
        receipt=ledger.admit(Request(session,tick,total,tag))
        if receipt.status==Admission.PASS:
            if change_limit:
                write(6)  # Wait for native quota result before a concurrent policy update.
                cfg(True,session,8,6)
            for i,(raw,cost) in enumerate(zip(data,costs)):
                write(4,tag,i,cost,i+1==len(costs),raw,rng.randrange(0,7))
            delivered+=len(costs)
        finish(receipt.status,len(costs) if receipt.status==Admission.PASS else 0,total,
               receipt.retry,receipt.epoch)

    cfg(False,0,8,6)
    cfg(True,0,8,5)
    group(0,1,[3,3])
    group(0,1,[2,2],change_limit=True)
    group(0,1,[1,1,1])
    group(0,9,[1,1,1])
    group(0,8,[1])
    group(sessions,9,[1])

    header(0,10,0)
    finish(8,0,0)
    header(0,10,2)
    data_row(99,1,False)
    data_row(98,1,True,alternate=tag+1)
    finish(9,0,1)
    header(0,10,1)
    data_row(97,0,True)
    finish(10,0,0)
    header(0,10,2)
    data_row(96,maximum,False)
    data_row(95,1,True)
    finish(11,0,maximum)
    header(0,10,1)
    write(3)
    finish(12,0,0)

    for key in range(1,sessions):
        cfg(True,key,1+(key%8),5+key)
    now=10
    for i in range(random_groups):
        session=rng.randrange(sessions)
        now+=rng.choice((0,0,1,3,8))
        costs=[rng.randrange(1,6) for _ in range(rng.randint(1,depth))]
        if i%21==0:
            cfg(True,session,0,0)
            group(session,now,costs)
            cfg(True,session,rng.randrange(1,9),rng.randrange(3,15))
        elif i%11==0:
            cfg(False,0,rng.randrange(1,9),rng.randrange(3,23))
        group(session,now,costs)
    destination.write_text("\n".join(events)+"\n")
    print(f"Burst model: {groups} receipts and {delivered} authorized payloads")


if __name__=="__main__":
    cli=ArgumentParser(description=__doc__)
    cli.add_argument("output",type=Path)
    cli.add_argument("--sessions",type=int,required=True)
    cli.add_argument("--depth",type=int,required=True)
    cli.add_argument("--seed",type=int,required=True)
    cli.add_argument("--groups",type=int,default=180)
    args=cli.parse_args()
    build(args.output,args.sessions,args.depth,args.seed,args.groups)
