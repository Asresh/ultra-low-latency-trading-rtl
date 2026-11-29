"""Directed restart, drain and seeded pressure traces for the membership journal."""

from argparse import ArgumentParser
from collections import Counter, deque
from pathlib import Path
from random import Random

from membership_checkpoint import MembershipArchive
from replay_checkpoint import Archive
from membership_model import Change, Membership, Profile, beat_word, change_word, expected_wires
from replay_model import Beat


def enqueue_frame(queue,g,tag,count=1):
    for index in range(count):
        tail = index+1==count
        keep = 1 if tail else g.full_mask
        data = tag + index*3 | (0xbe << 8)
        queue.append(Beat(data,keep,tail,tag))


def issue(model, mask, enabled, follow, tag, starts=None, epoch=None, version=None):
    return Change(model.journal.epoch if epoch is None else epoch,model.version if version is None else version,
                  mask,enabled,follow,tuple(starts or [0]*model.g.ports),tag)


def directed(edge,model,commands,packets):
    g = model.g
    all_ports = g.port_mask
    changed = 3 if g.ports>1 else 1
    if edge==1:
        commands.append(issue(model,all_ports,all_ports,all_ports,0x11))
    if edge==10:
        enqueue_frame(packets,g,0x41,min(2,g.max_beats))
    if edge in (13,16,19,22,25,28,31,34,37,40,43,46,49,52,55,58,61,64,67,70):
        enqueue_frame(packets,g,edge)
    if edge==18:
        commands.append(issue(model,changed,changed & ~1,changed & ~1,0x12))
    if edge==39:
        commands.append(issue(model,1,1,1,0x13,version=0))
    if edge==44:
        commands.append(issue(model,1,1,1,0x14,epoch=model.journal.epoch^1))
    if edge==48:
        commands.append(issue(model,1,1,1,0x15,starts=[1]+[0]*(g.ports-1)))
    if edge==53:
        commands.append(issue(model,1,1,0,0x16,starts=[model.journal.next_sequence+1]+[0]*(g.ports-1)))
    if edge==57:
        commands.append(issue(model,1,1,0,0x17,starts=[max(0,model.journal.earliest-1)]+[0]*(g.ports-1)))
    ready = all_ports & (~1 if edge<27 or 72<=edge<84 else all_ports)
    return ready, edge not in range(34,41), edge not in range(80,83), edge in (11,19,20,74,78,82)


def random_change(model,rng,tag):
    g = model.g
    mask=rng.randrange(g.port_mask+1)
    enabled=rng.randrange(g.port_mask+1) & mask
    following=rng.randrange(g.port_mask+1) & enabled
    starts=[rng.randrange(model.journal.next_sequence+1) if enabled & ~following & (1<<port) else 0
            for port in range(g.ports)]
    epoch=model.journal.epoch if rng.randrange(8) else model.journal.epoch^1
    version=model.version if rng.randrange(8) else model.version^1
    if rng.randrange(10)==0:
        enabled ^= 1
    return issue(model,mask,enabled,following,tag,starts,epoch,version)


def generate(path,p,count,seed):
    g = p.journal
    model, rng, stats = Membership(p),Random(seed),Counter()
    commands, packets = deque(),deque()
    checkpoint_pending = False
    restart = None
    saved_snapshot = None
    epoch, start = 7,10
    with path.open("w") as out:
        for edge in range(count+145):
            reset = edge in (0,84) or (edge>145 and edge%439==0)
            if reset:
                checkpoint_pending = False
                if edge==84:
                    snap = saved_snapshot
                    assert snap is not None and snap.members
                    native_image = Archive(g,snap.epoch,snap.next,tuple(model.journal.packets))
                    sealed = MembershipArchive(native_image,snap,p.version_w)
                    restored = MembershipArchive.decode(sealed.encode())
                    target_epoch = (epoch+1) % (1<<g.epoch_bits)
                    restart = (restored.restore(target_epoch,0x21),snap.next)
                    start = restart[0].seed
                elif edge:
                    start = 10
                if edge:
                    epoch = (epoch+1) % (1<<g.epoch_bits)
                commands.clear()
                packets.clear()
                ready,result_ready,snapshot_ready,report_ready = 0,False,False,False
            elif edge<84:
                ready,result_ready,snapshot_ready,cp = directed(edge,model,commands,packets)
                checkpoint_pending |= cp
                report_ready = edge not in (14,15,20,21)
            elif edge<145:
                ready,result_ready,snapshot_ready,report_ready = g.port_mask,True,True,True
                if edge==85:
                    plan,_ = restart
                    packets.extend(plan.beats)
                if restart and not packets and model.journal.next_sequence==restart[1] and edge>85:
                    plan,_ = restart
                    if plan.change:
                        commands.append(plan.change)
                    restart = None
                checkpoint_pending |= edge==127
            else:
                if not commands and rng.randrange(8)==0:
                    commands.append(random_change(model,rng,edge & 0xff))
                if not packets and rng.randrange(4):
                    enqueue_frame(packets,g,edge & 0xff,rng.randrange(1,g.max_beats+1))
                ready=sum(1<<port for port in range(g.ports) if (edge+13*port)%31>12 and rng.randrange(6))
                result_ready=rng.randrange(4)!=0
                snapshot_ready=rng.randrange(4)!=0
                report_ready=rng.randrange(4)!=0
                checkpoint_pending |= rng.randrange(8)==0

            c = commands[0] if commands else None
            b = packets[0] if packets else None
            pins,notes = model.run(reset,epoch,start,c,result_ready,checkpoint_pending,snapshot_ready,b,report_ready,ready)
            fields=(reset,epoch,start,c is not None,change_word(c,p),result_ready,checkpoint_pending,snapshot_ready,
                    b is not None,beat_word(b,g),report_ready,ready,*expected_wires(pins,p))
            out.write(" ".join(f"{int(value):x}" for value in fields)+"\n")
            if c and pins[0]:
                commands.popleft()
            if b and pins[5] and pins[5].source_ready:
                packets.popleft()
            if pins[3] and snapshot_ready:
                saved_snapshot = pins[3]
            checkpoint_pending &= not pins[1]
            stats.update({event:int(flag) for event,flag in notes.items()})
    print(f"Membership {g.ports} ports retain {g.retain}, {count+145} cycles {dict(stats)}")


def main():
    p = ArgumentParser(description=__doc__)
    p.add_argument("output",type=Path)
    p.add_argument("--ports",type=int,default=3)
    p.add_argument("--retain",type=int,default=4)
    p.add_argument("--cycles",type=int,default=3500)
    p.add_argument("--seed",type=int,default=15178)
    args=p.parse_args()
    generate(args.output,Profile(args.ports,args.retain),args.cycles,args.seed)


if __name__=="__main__":
    main()
