"""Pin-exact composed repair and native journal workloads."""

from argparse import ArgumentParser
from collections import Counter, deque
from pathlib import Path
from random import Random

from replay_model import Beat, Configuration, Op
from repair_model import Nack, Profile, System, high, low


def directed(g, edge, native, beats, host_items, nacks, sessions):
    all_peers=(1<<g.peers)-1
    if edge==1:
        host_items.append(Configuration(Op.FOLLOW,0,9,tag=0x11))
    if edge==2:
        if g.max_beats>1:
            beats.append(Beat(0x17,(1<<g.data_bytes)-1,False,0xa0))
        beats.append(Beat(0xa5,1,True,0xa0))
        beats.append(Beat(0xbb,1,True,0xa1))
    if edge==7:
        nacks.append(Nack(0,10,9,11,0x20))
    if edge==8 and g.peers>1:
        nacks.append(Nack(1,11,9,11,0x21))
    if edge==9:
        nacks.append(Nack(0,10,9,11,0x22))
        # Host control response is held while the private seek still runs.
        host_items.append(Configuration(Op.QUERY,0,9,tag=0x12))
    if edge==12:
        nacks.append(Nack(g.peers,10,9,11,0x23))
    if edge==17 and g.peers>1:
        sessions[1]=30
    if edge==18 and g.peers>1:
        sessions[1]=11
    if edge==21 and g.peers>2:
        nacks.append(Nack(2,12,9,11,0x24))
    if edge==22:
        nacks.append(Nack(0,31,9,11,0x25))
    if edge==23:
        nacks.append(Nack(0,10,8,11,0x26))
    if edge==24:
        nacks.append(Nack(0,10,9,126,0x27))
        for i in range(g.retain+2):
            beats.append(Beat(0xc0+i,1,True,0xb0+i))
    if edge==34:
        nacks.append(Nack(0,10,9,10,0x28))
    if edge==42:
        host_items.append(Configuration(Op.REPLAY,g.live,9,10,tag=0x13))
    return (edge==0,9,10,not 40<=edge<48,not 8<=edge<20,
            (1<<g.live)-1,all_peers,not 9<=edge<11,
            all_peers ^ ((1<<1) if g.peers>1 and edge<20 else 0))


def build(path,g,seed,cycles):
    rng=Random(seed)
    system=System(g)
    beats,host_items,nacks=deque(),deque(),deque()
    sessions=[10+p for p in range(g.peers)]
    stats=Counter()
    total=67+cycles
    with path.open("w") as out:
        for edge in range(total):
            if edge<67:
                reset,epoch,first,report_ready,host_ready,live_ready,enabled,n_ready,repair_ready=directed(
                    g,edge,system.native,beats,host_items,nacks,sessions)
            else:
                reset=edge%157==0
                epoch=(edge//157)%15+1
                first=rng.randrange(12)
                if reset:
                    beats.clear()
                    host_items.clear()
                    nacks.clear()
                if not reset and not beats and rng.randrange(4)!=0:
                    tag=rng.randrange(256)
                    length=rng.randint(1,g.max_beats+1)
                    for number in range(length):
                        last=number==length-1
                        keep=((1<<rng.randint(1,g.data_bytes))-1 if last else (1<<g.data_bytes)-1)
                        if rng.randrange(61)==0:
                            keep=0
                        beats.append(Beat(rng.getrandbits(8*g.data_bytes),keep,last,tag))
                if not reset and not host_items and rng.randrange(8)==0:
                    host_items.append(Configuration(rng.choice((Op.FOLLOW,Op.REPLAY,Op.QUERY,Op.DETACH)),
                        rng.randrange(g.live+1),system.native.epoch,0,rng.randrange(256)))
                if not reset and not nacks and rng.randrange(6)<5:
                    p=rng.randrange(g.peers if rng.randrange(11) else g.peers+1)
                    session=sessions[min(p,g.peers-1)] ^ int(rng.randrange(9)==0)
                    req_epoch=system.native.epoch ^ int(rng.randrange(13)==0)
                    seq=max(0,system.native.next_sequence-rng.choice((0,1,1,2,2,g.retain+3)))
                    nacks.append(Nack(p,session,req_epoch,seq,rng.randrange(256)))
                if not reset and rng.randrange(25)==0:
                    p=rng.randrange(g.peers)
                    sessions[p]=sessions[p]%63+1
                report_ready=rng.randrange(5)!=0
                host_ready=rng.randrange(4)==0
                live_ready=rng.getrandbits(g.live)
                enabled=(1<<g.peers)-1 if rng.randrange(14) else rng.getrandbits(g.peers)
                n_ready=rng.randrange(4)!=0
                repair_ready=0 if edge%110<43 else rng.getrandbits(g.peers)
            beat=beats[0] if beats else None
            host=host_items[0] if host_items else None
            nack=nacks[0] if nacks else None
            expected,activity=system.step(reset,epoch,first,beat,report_ready,host,host_ready,live_ready,
                                          enabled,sessions,nack,n_ready,repair_ready)
            drive=(reset,epoch,first,beat is not None,
                   0 if beat is None else high((beat.data,g.data_bytes*8),(beat.keep,g.data_bytes),
                                                (beat.last,1),(beat.tag,g.tw)),report_ready,
                   host is not None,0 if host is None else high((host.op,2),(host.port,g.live.bit_length()),
                                            (host.epoch,g.ew),(host.sequence,g.sw),(host.tag,g.tw)),
                   host_ready,live_ready,enabled,low(sessions,g.pw),nack is not None,
                   0 if nack is None else high(*nack.fields(g)),n_ready,repair_ready)
            out.write(" ".join(f"{int(x):x}" for x in (*drive,*expected))+"\n")
            if beat is not None and expected[0]:
                beats.popleft()
            if host is not None and expected[3]:
                host_items.popleft()
            if nack is not None and expected[11]:
                nacks.popleft()
            for key,value in activity.items():
                if key=="receipt":
                    if value is not None:
                        stats[f"nack-{value}"]+=1
                else:
                    stats[key]+=value
    print(f"Repair oracle peers={g.peers} entries={g.entries} journal={g.retain}, {total} edges {dict(stats)}")


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("out",type=Path)
    parser.add_argument("--peers",type=int,default=3)
    parser.add_argument("--entries",type=int,default=3)
    parser.add_argument("--wait",type=int,default=4)
    parser.add_argument("--live",type=int,default=1)
    parser.add_argument("--retain",type=int,default=3)
    parser.add_argument("--seed",type=int,default=15041)
    parser.add_argument("--cycles",type=int,default=3800)
    args=parser.parse_args()
    build(args.out,Profile(args.peers,args.entries,args.wait,args.live,args.retain),args.seed,args.cycles)


if __name__=="__main__":
    main()
