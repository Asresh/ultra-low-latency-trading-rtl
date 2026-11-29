"""Drive independent producer queues and a simulated native command endpoint."""

from argparse import ArgumentParser
from collections import Counter, deque
from pathlib import Path
from random import Random

from command_mailbox_model import COMMAND_W, Change, Geometry, Item, Mailboxes, expected_words, high, lanes
from ouch_model import Command, CommandKind, Notice, NoticeKind


def directed(edge,model,sources,changes,replies):
    if edge==1:
        changes.append(Change(0,0,True,0))
    if edge==2:
        sources[0].append(Item(1,Command(CommandKind.ENTER,0,0x99,quantity=5)))
        if model.g.producers>1 and model.g.slots>1:
            sources[1].append(Item(1,Command(CommandKind.QUERY,1,0x99)))
    if edge==3 and model.g.slots>1:
        changes.append(Change(1,min(1,model.g.producers-1),True,0))
    if edge==5:
        changes.append(Change(0,0,False,1))
    if edge==6 and model.g.slots>1:
        sources[min(1,model.g.producers-1)].append(Item(1,Command(CommandKind.ENTER,1,0x99,quantity=12)))
    if edge==25:
        changes.append(Change(0,0,False,1))
    if edge==28:
        changes.append(Change(0,min(1,model.g.producers-1),True,1))
    if edge==33:
        index=min(1,model.g.producers-1)
        sources[index].append(Item(1,Command(CommandKind.QUERY,0,0x15)))
        sources[index].append(Item(2,Command(CommandKind.ENTER,0,0x16)))
    if edge==43:
        request=(Command(CommandKind.CANCEL,0,0xfc,ref=2) if model.g.depth==1 else
                 Command(CommandKind.QUERY,0,0xfc))
        sources[min(1,model.g.producers-1)].append(Item(2,request))
    if edge==48:
        replies.append(Notice(NoticeKind.COMMAND,slot=0,tag=0xfd))
    return edge>=9,edge not in (6,7,8),edge not in (25,26),edge==25,False,(
        (1<<model.g.producers)-1 if edge>=16 else ((1<<model.g.producers)-1)&~1)


def random_item(model,rng,producer,tag):
    g=model.g
    options=[slot for slot,owner in enumerate(model.owners) if owner==producer]
    slot=rng.choice(options) if options and rng.randrange(5) else rng.randrange(g.slots+1)
    gen=model.generations[slot] if slot<g.slots else 0
    if rng.randrange(8)==0:
        gen^=1
    kind=rng.randrange(5)
    ref=rng.randrange(1,200) if kind in (CommandKind.CANCEL,CommandKind.RETRY) else 0
    prev=rng.randrange(1,200) if kind==CommandKind.REPLACE else 0
    if rng.randrange(21)==0:
        kind=7
    return Item(gen,Command(kind,slot,tag,ref,prev,quantity=rng.randrange(500),price=rng.randrange(1000)))


def generate(path,g,count,seed):
    model,rng,stats=Mailboxes(g),Random(seed),Counter()
    sources=[deque() for _ in range(g.producers)]
    changes,replies=deque(),deque()
    hwm=0
    with path.open("w") as out:
        for edge in range(65+count):
            reset=edge==0 or edge>65 and edge%337==0
            if reset:
                changes.clear()
                replies.clear()
                for q in sources:
                    q.clear()
                hwm=0xffffffff if edge%3==1 else 0
                flags=(False,False,False,False,False,0)
            elif edge<65:
                flags=directed(edge,model,sources,changes,replies)
            else:
                if not changes and rng.randrange(6)==0:
                    slot=rng.randrange(g.slots+int(rng.randrange(10)==0))
                    owner=rng.randrange(g.producers)
                    enabled=rng.randrange(5)!=0
                    gen=model.generations[slot] if slot<g.slots else 0
                    changes.append(Change(slot,owner if enabled else 0,enabled,gen if rng.randrange(7) else gen^1))
                for p,q in enumerate(sources):
                    if not q and rng.randrange(4):
                        q.append(random_item(model,rng,p,edge & 0xffff))
                if not replies and rng.randrange(10)==0:
                    replies.append(Notice(NoticeKind.SYSTEM,seq=edge))
                flags=(rng.randrange(4)!=0,rng.randrange(5)>1,rng.randrange(4)!=0,rng.randrange(8)==0,
                       rng.randrange(9)==0,sum(1<<p for p in range(g.producers) if rng.randrange(6)>1))
            native_ready,notice_ready,ctl_ready,live,pending,result_ready=flags
            offers=[q[0] if q else None for q in sources]
            c=changes[0] if changes else None
            packet=replies[0] if replies else None
            pins,notes=model.step(reset,offers,result_ready,c,ctl_ready,live,pending,hwm,native_ready,packet,notice_ready)
            if c and pins[2]:
                changes.popleft()
            if packet and pins[5]:
                replies.popleft()
            for p,row in enumerate(offers):
                if row and pins[0] & (1<<p):
                    sources[p].popleft()
            n=pins[4]
            old_hwm=hwm
            if n and native_ready:
                accepted=edge<65 or rng.randrange(6)>0
                if accepted and n.kind in (CommandKind.ENTER,CommandKind.REPLACE):
                    assert n.ref>hwm
                    hwm=n.ref
                if edge>=65 and rng.randrange(4)==0:
                    replies.append(Notice(NoticeKind.EXECUTE,slot=n.slot,ref=n.ref,seq=edge))
                wrong_tag=n.tag==0xfc and n.kind==CommandKind.QUERY
                wrong_ref=n.tag==0xfc and n.kind!=CommandKind.QUERY
                replies.append(Notice(NoticeKind.COMMAND,0 if accepted else 19,n.slot,
                                      n.tag ^ int(wrong_tag),ref=n.ref ^ int(wrong_ref)))
            ctl=high((c.slot,8),(c.owner,g.pw),(c.enabled,1),(c.expected,g.genw)) if c else 0
            fields=(reset,sum(1<<p for p,row in enumerate(offers) if row),
                    lanes((row.command.pack() if row else 0 for row in offers),COMMAND_W),
                    lanes((row.generation if row else 0 for row in offers),g.genw),
                    result_ready,c is not None,ctl,ctl_ready,live,pending,old_hwm,native_ready,
                    packet is not None,packet.pack() if packet else 0,notice_ready,*expected_words(pins,g))
            out.write(" ".join(f"{int(value):x}" for value in fields)+"\n")
            stats.update(notes)
    print(f"Mailbox {g.producers} producers/depth {g.depth}/{g.slots} slots, {65+count} cycles {dict(stats)}")


def main():
    p=ArgumentParser(description=__doc__)
    p.add_argument("out",type=Path)
    p.add_argument("--producers",type=int,default=3)
    p.add_argument("--depth",type=int,default=3)
    p.add_argument("--slots",type=int,default=4)
    p.add_argument("--cycles",type=int,default=3300)
    p.add_argument("--seed",type=int,default=70343)
    a=p.parse_args()
    generate(a.out,Geometry(a.producers,a.depth,a.slots),a.cycles,a.seed)


if __name__=="__main__":
    main()
