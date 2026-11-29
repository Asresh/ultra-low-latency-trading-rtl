"""Produce replayable directed and randomized fragment-assembly fixtures."""

from argparse import ArgumentParser
from collections import Counter, deque
from pathlib import Path
from random import Random

from fragment_reassembly_model import (
    Fragment, Geometry, Identity, Reassembly, fragment_wire, identity_wire,
    pack, result_wire, tx_wire, vector_lanes,
)


def make_fragment(g, flow, run, seq, total, offset, body, keep=None):
    assert len(body) <= g.iw
    word = int.from_bytes(body.ljust(g.iw, b"\xfe"), "little")
    return Fragment(Identity(flow, run, seq), total, offset, (1 << len(body))-1 if keep is None else keep, word)


def directed(edge, sim, pending, drops):
    g, run = sim.g, sim.run
    def put(lane, flow, seq, total, offset, data, **changes):
        pending[lane % g.lanes].append(make_fragment(g, flow, changes.pop("run", run), seq,
                                                      total, offset, data, **changes))

    body = bytes(range(0x31, 0x31 + 2*g.iw+1))
    tail = body[g.iw:2*g.iw]
    if edge == 1:
        put(0, 0, 1, 1, 0, b"Z")
        put(1, 0, 0, len(body), g.iw, tail)
    if edge == 3 and g.flows > 1:
        put(2, 1, 0, 1, 0, b"K")
    if edge == 4:
        put(1, 0, 0, len(body), g.iw, b"!")
    if edge == 5:
        put(1, 0, 0, len(body), g.iw, tail)
    if edge == 6 and g.iw > 1:
        put(1, 0, 0, len(body), g.iw-1, body[g.iw-1:g.iw+1])
    if edge == 7:
        put(1, 0, 0, len(body)-1, 0, b"L")
    if edge == 8:
        put(1, g.flows, 0, 1, 0, b"F")
        drops.append(Identity(g.flows, run, 0))
    if edge == 9:
        put(1, 0, 0, 1, 0, b"R", run=run^1)
        if g.flows > 1:
            drops.append(Identity(1, run, 0))
    if edge == 10:
        put(1, 0, g.window, 1, 0, b"W")
    if edge == 11:
        put(1, 0, 0, len(body), 65535, b"B")
    if edge == 12:
        put(0, 0, 0, len(body), 0, body[:g.iw])
    if edge == 13:
        put(1, 0, 0, len(body), 2*g.iw, body[-1:])
    if edge == 27:
        drops.append(Identity(0, run^1, 2))
    if edge == 29:
        put(0, 0, 2, 2, 0, b"A")
    if edge == 31:
        put(1, 0, 3, 1, 0, b"G")
    if edge == 36:
        drops.append(Identity(0, run, 2))
    if edge == 39:
        put(0, 0, 2, 2, 1, b"B")
    if 52 <= edge < 100 and g.flows > 1 and not drops and 1 not in sim.closed:
        drops.append(Identity(1, run, sim.next[1]))
    if edge == 103 and g.flows > 1:
        put(0, 1, 0, 1, 0, b"X")
    ready = (1 << g.lanes)-1
    if 2 <= edge <= 7:
        ready &= ~1
    return ready, edge not in (9, 10, 27, 28, 36, 37), edge >= 19 and edge not in (20, 22, 38)


def random_fragment(sim, rng, payloads):
    g = sim.g
    flow = rng.randrange(g.flows)
    seq = sim.next[flow] + rng.randrange(g.window)
    seq = min(g.sequence_limit, seq)
    word = payloads.setdefault((flow, seq), rng.randbytes(rng.randint(1,g.capacity)))
    candidates = list(range(0,len(word),g.iw))
    row = sim.frames.get((flow,seq))
    if row and not row.complete and rng.randrange(4):
        candidates = [offset for offset in candidates if offset not in row.pieces] or candidates
    offset = rng.choice(candidates)
    body = word[offset:offset+g.iw]
    run, total, keep = sim.run, len(word), (1 << len(body))-1
    fault = rng.randrange(22)
    if fault == 0:
        flow = g.flows
    elif fault == 1:
        run ^= 1
    elif fault == 2:
        seq = max(0, sim.next[flow]-1)
    elif fault == 3:
        seq = min(sim.next[flow]+g.window,g.sequence_limit)
    elif fault == 4:
        keep = 0
    elif fault == 5:
        total = g.capacity+1
    elif fault == 6:
        body = bytes([body[0]^0x80])+body[1:]
    elif fault == 7:
        offset = rng.randrange(total)
    return make_fragment(g,flow,run,seq,total,offset,body,keep)


def build(path,g,count,seed):
    pending = [deque() for _ in range(g.lanes)]
    drop_pending = deque()
    rng, sim, stats = Random(seed), Reassembly(g), Counter()
    payloads = {}
    run = 5
    with path.open("w") as out:
        for edge in range(count+115):
            reset = edge == 0 or (edge > 115 and edge % 239 == 0)
            if reset:
                run = run % ((1 << g.run_w)-1)+1
                for queue in (*pending,drop_pending):
                    queue.clear()
                payloads.clear()
                report_ready, drop_ready, tx_ready = 0, False, False
            elif edge < 115:
                report_ready, drop_ready, tx_ready = directed(edge,sim,pending,drop_pending)
            else:
                for queue in pending:
                    if not queue and rng.randrange(5):
                        queue.append(random_fragment(sim,rng,payloads))
                if not drop_pending and rng.randrange(11) == 0:
                    flow = rng.randrange(g.flows)
                    seq = sim.next[flow] if rng.randrange(4) else rng.randrange(g.sequence_limit+1)
                    drop_pending.append(Identity(flow,run,seq))
                report_ready = sum(1 << lane for lane in range(g.lanes) if rng.randrange(5)>1)
                drop_ready = rng.randrange(4)>0
                tx_ready = edge%31>9 and rng.randrange(5)>1
            fragments = [queue[0] if queue else None for queue in pending]
            drop = drop_pending[0] if drop_pending else None
            expected, events = sim.cycle(reset,run,fragments,report_ready,drop,drop_ready,tx_ready)
            accepted,reports,can_drop,d_reply,tx,obs = expected
            for lane in range(g.lanes):
                if accepted & (1 << lane):
                    pending[lane].popleft()
            if drop and can_drop:
                drop_pending.popleft()
            for key,val in events.items():
                if (key == "packet" and val) or (key != "packet" and val is not None):
                    stats[key,val] += 1
            fields = (
                reset, run, sum(1 << lane for lane,f in enumerate(fragments) if f),
                vector_lanes((fragment_wire(f,g) for f in fragments),g.flow_w+g.run_w+g.seq_w+32+9*g.iw),
                report_ready, drop is not None, pack(*identity_wire(drop,g)) if drop else 0,
                drop_ready,tx_ready,accepted,
                vector_lanes((result_wire(r,g,4) for r in reports),g.flow_w+g.run_w+g.seq_w+21),
                can_drop,result_wire(d_reply,g,2),tx_wire(tx,g),*obs,
            )
            out.write(" ".join(f"{int(field):x}" for field in fields)+"\n")
    print(f"Fragment tape {g.lanes} lanes/{g.flows} flows/W{g.window}, {count+115} cycles {dict(stats)}")


def main():
    p = ArgumentParser(description=__doc__)
    p.add_argument("output",type=Path)
    p.add_argument("--lanes",type=int,default=3)
    p.add_argument("--flows",type=int,default=2)
    p.add_argument("--window",type=int,default=3)
    p.add_argument("--capacity",type=int,default=24)
    p.add_argument("--in-width",type=int,default=4)
    p.add_argument("--out-width",type=int,default=3)
    p.add_argument("--seed",type=int,default=10351)
    p.add_argument("--cycles",type=int,default=3700)
    args = p.parse_args()
    g = Geometry(args.lanes,args.flows,args.window,args.capacity,args.in_width,args.out_width)
    build(args.output,g,args.cycles,args.seed)


if __name__ == "__main__":
    main()
