"""Build exact pin vectors for sharing, quota, recovery, and byte ordering."""

from argparse import ArgumentParser
from collections import Counter, deque
from dataclasses import replace
from pathlib import Path
from random import Random

from channel_pool_model import Beat, Config, Geometry, Pool


def packet(payload, width, tag, start=True):
    for offset in range(0,len(payload),width):
        part=payload[offset:offset+width]
        lanes=(1<<len(part))-1
        yield Beat(part.ljust(width,b"\xdd"),tag,lanes,start and offset==0,offset+width>=len(payload))


def directed(g, edge, queues, configs, pool):
    width=g.ingress
    f1,f2=min(g.flows-1,1),min(g.flows-1,2)
    if edge==1:
        queues[0].extend(packet(bytes(range(1, min(g.capacity,2*width+1)+1)),width,0x21))
        queues[0].extend(packet(b"b",width,0x22))
        queues[0].extend(packet(b"c",width,0x22))
        queues[0].extend(packet(b"d",width,0x24))
        queues[0].extend(packet(b"e",width,0x25))
    if edge==7 and g.flows>1:
        queues[f1].extend(packet(b"A",width,0x30))
        queues[f2].extend(packet(b"B",width,0x40))
    if edge==9:
        configs.append(Config(0,0,0))
    if edge==11:
        configs.append(Config(g.flows,0,0))
    if edge==13:
        configs.append(Config(0,min(g.slots,1),0))
    if edge==15 and g.flows>1:
        configs.append(Config(f1,g.slots,g.slots))
    if edge==24:
        configs.append(Config(0,min(g.slots,1),g.slots))
    if edge==27:
        # Wrong tag drops the frame's allocation before its eventual LAST.
        first=Beat(b"q"*width,0x71,(1<<width)-1,True,False)
        bad=replace(first,tag=0x72,first=False)
        queues[f2].extend((first,bad))
    if edge==28 and g.flows>2:
        queues[f1].extend(packet(b"Y",width,0x70))
    if edge==31 and g.flows>2:
        queues[f1].extend(packet(b"Z",width,0x76))
    if edge==34:
        queues[f2].append(Beat(b"q"*width,0x72,(1<<width)-1,False,True))
    if edge==38:
        # The source deliberately omits LAST. A flush closes it later.
        queues[f1].append(Beat(b"r"*width,0x73,(1<<width)-1,True,False))
    abort=(1<<f1) if edge==47 and pool.assemblies[f1] is not None else 0
    if edge==51:
        queues[f1].extend(packet(b"z",width,0x74))
        queues[f2].extend(packet(b"k",width,0x75,start=False))
    all_reports=(1<<g.flows)-1
    reports=all_reports ^ (1<<f1) if g.flows>1 and 8<=edge<18 else all_reports
    return edge==0,abort,edge>=19,reports,not 10<=edge<15


def random_packet(g, rng, edge):
    size=rng.randint(1,max(1,min(g.capacity+2*g.ingress,7*g.ingress)))
    body=bytes(rng.randrange(256) for _ in range(size))
    tag=rng.choice((1,0x17,edge & 0xffff))
    beats=list(packet(body,g.ingress,tag))
    fault=rng.randrange(15)
    index=rng.randrange(len(beats))
    if fault==0:
        beats[0]=replace(beats[0],first=False)
    elif fault==1:
        beats[index]=replace(beats[index],keep=0)
    elif fault==2 and len(beats)>1:
        beats[-1]=replace(beats[-1],tag=tag ^ 1)
    elif fault==3 and len(beats)>1:
        beats[-1]=replace(beats[-1],first=True)
    return beats


def build(path, g, seed, cycles, saturation=False):
    rng=Random(seed)
    pool=Pool(g)
    queues=[deque() for _ in range(g.flows)]
    configs=deque()
    totals=Counter()
    total_edges=64+cycles
    saturating_beats=(65535//g.ingress+3) if saturation else 0
    if saturation:
        total_edges+=saturating_beats+4
    with path.open("w") as out:
        for edge in range(total_edges):
            if edge<64:
                reset,abort,m_ready,reports,cfg_sink=directed(g,edge,queues,configs,pool)
            elif edge<64+cycles:
                reset=edge%317==0
                if reset:
                    for q in queues:
                        q.clear()
                    configs.clear()
                abort=0
                for flow in range(g.flows):
                    if not reset and not queues[flow] and rng.randrange(5)!=0:
                        queues[flow].extend(random_packet(g,rng,edge))
                    if pool.assemblies[flow] is not None and rng.randrange(55)==0:
                        abort |= 1<<flow
                if not reset and not configs and rng.randrange(18)==0:
                    idx=rng.randrange(g.flows+1)
                    limit=rng.randrange(g.slots+1)
                    configs.append(Config(idx,rng.randrange(limit+1),limit))
                m_ready=edge%39>11 and rng.randrange(5)!=0
                reports=sum(1<<f for f in range(g.flows) if rng.randrange(5)>1)
                cfg_sink=rng.randrange(4)>0
            else:
                step=edge-(64+cycles)
                reset=step==0
                abort=0
                m_ready=cfg_sink=True
                reports=(1<<g.flows)-1
                if reset:
                    for q in queues:
                        q.clear()
                    configs.clear()
                elif step<=saturating_beats:
                    queues[0].append(Beat(b"v"*g.ingress,0x5566,(1<<g.ingress)-1,
                                          False,step==saturating_beats))
            offered=[q[0] if q else None for q in queues]
            config=configs[0] if configs else None
            result,activity=pool.cycle(reset,offered,abort,m_ready,reports,config,cfg_sink)
            offered_mask=sum(1<<i for i,b in enumerate(offered) if b is not None)
            packed_beats=sum(b.wire(g.ingress) << ((g.ingress*9+18)*flow)
                             for flow,b in enumerate(offered) if b is not None)
            fields=(reset,offered_mask,packed_beats,abort,m_ready,reports,
                    config is not None,config.wire(g) if config else 0,cfg_sink,*result)
            out.write(" ".join(f"{int(value):x}" for value in fields)+"\n")
            for flow in range(g.flows):
                if result[0] & (1<<flow):
                    queues[flow].popleft()
                if abort & result[1] & (1<<flow):
                    queues[flow].clear()
            if config and result[6]:
                configs.popleft()
            for key,value in activity.items():
                if key in ("cfg","verdict"):
                    if value is not None:
                        totals[f"{key}-{int(value)}"]+=1
                else:
                    totals[key]+=value
    print(f"Channel pool flows={g.flows} slots={g.slots}, {total_edges} cycles, {dict(totals)}")


def main():
    parser=ArgumentParser(description=__doc__)
    parser.add_argument("destination",type=Path)
    parser.add_argument("--flows",type=int,default=3)
    parser.add_argument("--slots",type=int,default=5)
    parser.add_argument("--in-width",type=int,default=3)
    parser.add_argument("--out-width",type=int,default=4)
    parser.add_argument("--capacity",type=int,default=24)
    parser.add_argument("--seed",type=int,default=10575)
    parser.add_argument("--cycles",type=int,default=3650)
    parser.add_argument("--saturation",action="store_true")
    args=parser.parse_args()
    g=Geometry(args.flows,args.slots,args.in_width,args.out_width,args.capacity)
    build(args.destination,g,args.seed,args.cycles,args.saturation)


if __name__=="__main__":
    main()
