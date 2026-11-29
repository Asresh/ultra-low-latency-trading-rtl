"""Directed and randomized receive coverage, pacing and rebind traces."""

from argparse import ArgumentParser
from collections import Counter, deque
from pathlib import Path
from random import Random

from receiver_model import Arrival, Frame, Geometry, Receiver, encode_input, expected_words, high


def simple(tag,g):
    return Frame(tag,1,(1,)+(0,)*(g.max_beats-1),(tag|0xee00,)+(0,)*(g.max_beats-1))


def random_frame(g,rng):
    count=rng.randint(1,g.max_beats)
    masks=[(1<<g.data_bytes)-1]*(count-1)
    masks.append((1<<rng.randint(1,g.data_bytes))-1)
    masks.extend([0]*(g.max_beats-count))
    if rng.randrange(21)==0:
        masks[0]=0
    return Frame(rng.randrange(1<<g.tw),count,tuple(masks),
                 tuple(rng.getrandbits(8*g.data_bytes) for _ in range(g.max_beats)))


def directed(edge,model,commands,live,repair):
    g=model.g
    if edge==1:
        commands.append((3,0,1,10))
    if edge==2:
        live.append(Arrival(3,1,11,frame=simple(0x41,g)))
    if edge==8:
        repair.append(Arrival(3,1,10,frame=simple(0x40,g),tag=10))
    if edge==9:
        live.append(Arrival(3,1,11,frame=simple(0x41,g)))
    if edge==11:
        live.append(Arrival(3,1,12,frame=simple(0x42,g)))
    if edge==18:
        live.append(Arrival(3,1,10,frame=simple(0x40,g)))
    hint=(3,16) if edge==20 else None
    if edge==28:
        repair.append(Arrival(3,1,model.next,resume=15,status=1,tag=model.next))
    if edge==34:
        live.append(Arrival(3,1,model.next,frame=simple(0x43,g)))
    if edge==41:
        live.append(Arrival(3,1,model.next+1,frame=simple(0x46,g)))
    if edge==44:
        live.append(Arrival(3,1,model.next+1,frame=simple(0x47,g)))
    if edge==51:
        commands.append((3,1,2,30))
    if edge==54:
        live.append(Arrival(3,1,30,frame=simple(0x62,g)))
        live.append(Arrival(3,2,30,frame=simple(0x63,g)))
    return hint,True,edge not in (5,6),True,edge>=13


def choose_live(g,model,rng):
    seq=min(g.limit,model.next+rng.randrange(g.window+3))
    if rng.randrange(7)==0:
        return Arrival(model.epoch,model.session,seq,min(seq+3,g.limit),status=1)
    body=random_frame(g,rng)
    if seq in model.covered and rng.randrange(3):
        body=model.covered[seq]
    return Arrival(model.epoch,model.session if rng.randrange(6) else model.session^1,seq,frame=body)


def choose_repair(g,model,rng):
    if model.requested and rng.randrange(5):
        seq=rng.choice(sorted(model.requested))
    else:
        seq=min(g.limit,model.next+rng.randrange(g.window+1))
    choice=rng.randrange(7)
    if choice==0:
        return Arrival(model.epoch,model.session,seq,min(g.limit,seq+2),status=1,tag=seq)
    if choice==1:
        return Arrival(model.epoch,model.session,seq,status=2,tag=seq)
    body=model.covered.get(seq,random_frame(g,rng))
    return Arrival(model.epoch,model.session,seq,frame=body,tag=seq,applicable=choice!=2)


def generate(path,g,count,seed):
    model,rng,stats=Receiver(g),Random(seed),Counter()
    commands,live,repair=deque(),deque(),deque()
    pending_hint=None
    with path.open("w") as out:
        for edge in range(count+70):
            reset=edge==0 or edge>70 and edge%401==0
            if reset:
                commands.clear()
                live.clear()
                repair.clear()
                pending_hint=None
                flags=(None,False,False,False,False)
            elif edge<70:
                flags=directed(edge,model,commands,live,repair)
            else:
                if not commands and (not model.session or rng.randrange(37)==0):
                    generation=min(model.session+1,(1<<g.session_w)-1)
                    commands.append((rng.randrange(1<<g.ew) or 1,model.session,generation,rng.randrange(58)))
                if not live and rng.randrange(3):
                    live.append(choose_live(g,model,rng))
                if not repair and rng.randrange(3):
                    repair.append(choose_repair(g,model,rng))
                hint=(model.epoch,min(g.limit,model.next+g.window)) if rng.randrange(9)==0 else None
                flags=(hint,rng.randrange(4)>0,rng.randrange(5)>1,rng.randrange(5)>1,
                       edge%51>18 and rng.randrange(5)>1)
            hint,ctl_ready,report_ready,n_ready,m_ready=flags
            if pending_hint is None:
                pending_hint=hint
            hint=pending_hint
            cmd=commands[0] if commands else None
            offered_live=live[0] if live else None
            offered_repair=repair[0] if repair else None
            pins,notes=model.step(reset,cmd,ctl_ready,hint,offered_live,offered_repair,report_ready,n_ready,m_ready)
            if cmd and pins[0]:
                commands.popleft()
            if hint and pins[2]:
                pending_hint=None
            if offered_live and pins[3]:
                live.popleft()
            if offered_repair and pins[4]:
                repair.popleft()
            c_word=high((cmd[0],g.ew),(cmd[1],g.session_w),(cmd[2],g.session_w),(cmd[3],g.sw)) if cmd else 0
            h_word=high((hint[0],g.ew),(hint[1],g.sw)) if hint else 0
            fields=(reset,cmd is not None,c_word,ctl_ready,hint is not None,h_word,
                    offered_live is not None,encode_input(offered_live,None,g),offered_repair is not None,
                    bool(offered_repair and offered_repair.applicable),encode_input(None,offered_repair,g),
                    report_ready,n_ready,m_ready,*expected_words(pins,g))
            out.write(" ".join(f"{int(value):x}" for value in fields)+"\n")
            stats.update(notes)
    print(f"Receiver W{g.window}/retry {g.retry}, {70+count} cycles {dict(stats)}")


def main():
    p=ArgumentParser(description=__doc__)
    p.add_argument("out",type=Path)
    p.add_argument("--window",type=int,default=5)
    p.add_argument("--retry",type=int,default=7)
    p.add_argument("--cycles",type=int,default=3600)
    p.add_argument("--seed",type=int,default=15171)
    args=p.parse_args()
    generate(args.out,Geometry(args.window,args.retry),args.cycles,args.seed)


if __name__=="__main__":
    main()
