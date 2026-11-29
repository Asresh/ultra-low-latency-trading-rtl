"""Check pin-level vector budgets, generations, and independent progress."""

from argparse import ArgumentParser
from collections import Counter
from pathlib import Path
from random import Random

from vector_credit_model import GrantStatus, Ledger, Progress, Reservation, ReturnStatus


def pack(pairs):
    value = 0
    for element, width in pairs:
        if not 0 <= int(element) < 1 << width:
            raise ValueError(f"{element} outside {width}-bit field")
        value = (value << width) | int(element)
    return value


def trace(path, cycles, lanes, slots, seed):
    rng = Random(seed)
    sw, lw = slots.bit_length(), lanes.bit_length()
    runw, genw, dw, bw = 5, 3, 4, 8
    ledger = Ledger(lanes, slots, (1 << genw) - 1, (8, 30), (5, 22))
    request = returned = grant = ack = None
    g_counts, a_counts, scopes = Counter(), Counter(), Counter()
    reuse = holds = early = 0

    def reservation(slot, lane, desc, size, tag, run=1):
        return Reservation(slot, lane, run, desc, size, tag, (tag * 0x10437) & 0xffffffff)

    def progress(slot, generation, mask, desc, size, tag, run=1):
        return Progress(slot, run, generation, mask, desc, size, tag)

    with path.open("w") as out:
        for cycle in range(cycles):
            phase = cycle % 400
            reset = phase == 0
            if reset:
                ledger.reset()
                request = returned = grant = ack = None
            if phase < 40:
                g_ready = phase not in (2, 3)
                a_ready = phase not in (3, 4)
                if request is None:
                    cases = {
                        1: (0,0,3,10),
                        5: (1,lanes-1,4,11),
                        7: (2,0,3,12),
                        11: (2,0,3,12),
                        15: (2,0,2,8),
                        23: (0,lanes-1,1,1),
                        27: (1,0,1,1),
                        30: ((1 << sw)-1,0,1,1),
                    }
                    if phase in cases:
                        request = reservation(*cases[phase], cycle)
                if returned is None:
                    returns = {
                        2: (0,1,1,3,0),
                        9: (0,1,1,2,0),
                        12: (0,1,1,2,0),
                        13: (0,1,3,1,7),
                        14: (0,1,2,0,7),
                        17: (0,1,2,0,11),
                        21: (1,1,0,0,0),
                        23: (0,1,3,3,10),
                        25: (0,1,3,1,1),
                    }
                    if phase in returns:
                        returned = progress(*returns[phase], cycle)
            elif phase < 75:
                # Advance one unused slot through its complete finite generation space.
                g_ready = a_ready = True
                if phase < 72:
                    warm = (phase - 40) % 4
                    index = (phase - 40) // 4
                    if warm == 0 and request is None:
                        request = reservation(slots-1,0,1,1,cycle)
                    elif warm == 2 and returned is None and index < 7:
                        returned = progress(slots-1,index+1,3,1,1,cycle)
            else:
                g_ready = rng.randrange(5) != 0
                a_ready = rng.randrange(4) != 0
                if request is None and rng.randrange(3):
                    if ledger.live and rng.randrange(3) == 0:
                        slot = rng.choice(tuple(ledger.live))
                    else:
                        slot = rng.randrange(slots)
                    lane = rng.randrange(lanes)
                    request = reservation(slot, lane, rng.randrange(1,7), rng.randrange(1,27),
                                          cycle, rng.randrange(1,1 << runw))
                if returned is None and rng.randrange(4):
                    active = [(slot, lease) for slot, lease in ledger.live.items() if lease.published]
                    if active:
                        slot, lease = rng.choice(active)
                        run, generation = lease.request.run, lease.generation
                        mask = rng.randrange(1,4)
                        desc = rng.randint(lease.descriptor_progress, lease.request.descriptors)
                        amount = rng.randint(lease.byte_progress, lease.request.size)
                        if rng.randrange(12) == 0:
                            run = (run + 1) % (1 << runw)
                        if rng.randrange(6) == 0:
                            desc, amount = lease.request.descriptors, lease.request.size
                        returned = progress(slot,generation,mask,desc if mask & 1 else 0,
                                            amount if mask & 2 else 0,cycle,run)
                    else:
                        returned = progress(0,1,3,1,1,cycle)

            s_ready = not reset and (grant is None or g_ready)
            r_ready = not reset and (ack is None or a_ready)
            request_word = 0 if request is None else pack((
                (1,1),(request.slot,sw),(request.lane,lw),(request.run,runw),
                (request.descriptors,dw),(request.size,bw),(request.tag,16),(request.payload,32)))
            return_word = 0 if returned is None else pack((
                (1,1),(returned.slot,sw),(returned.run,runw),(returned.generation,genw),
                (returned.mask,2),(returned.descriptors,dw),(returned.size,bw),(returned.tag,16)))
            grant_word = 0
            if grant:
                prior, verdict, generation, blocked = grant
                grant_word = pack(((1,1),(verdict,3),(prior.slot,sw),(prior.lane,lw),
                                   (prior.run,runw),(generation,genw),(prior.descriptors,dw),
                                   (prior.size,bw),(prior.tag,16),(prior.payload,32),(blocked,4)))
            ack_word = 0
            if ack:
                prior, verdict, freed_d, freed_b, closed = ack
                ack_word = pack(((1,1),(verdict,3),(prior.slot,sw),(prior.run,runw),
                                 (prior.generation,genw),(prior.tag,16),(freed_d,dw),(freed_b,bw),(closed,1)))
            port_d, port_b = ledger.used()
            lane_amounts = [ledger.used(lane) for lane in reversed(range(lanes))]
            lane_d = pack((amount[0],dw) for amount in lane_amounts)
            lane_b = pack((amount[1],bw) for amount in lane_amounts)
            active_mask = sum(1 << slot for slot in ledger.live)
            row = (reset,g_ready,a_ready,request_word,return_word,s_ready,r_ready,
                   grant_word,ack_word,port_d,port_b,lane_d,lane_b,active_mask)
            out.write(" ".join(f"{int(v):x}" for v in row) + "\n")
            if reset:
                continue
            if grant and g_ready:
                ledger.publish(*grant)
                g_counts[grant[1]] += 1
                scopes[grant[3]] += 1
                grant = None
            if ack and a_ready:
                a_counts[ack[1]] += 1
                ack = None
            holds += int(bool(grant or ack))
            retired_slot = None
            if returned and r_ready:
                ack = ledger.progress(returned)
                early += int(phase == 2 and ack[1] == ReturnStatus.STALE)
                retired_slot = returned.slot if ack[-1] else None
                returned = None
            if request and s_ready:
                grant = ledger.reserve(request)
                reuse += int(retired_slot == request.slot and grant[1] == GrantStatus.BOOKED)
                request = None
    if set(g_counts)!=set(GrantStatus) or set(a_counts)!=set(ReturnStatus) or not (holds and early and reuse):
        raise RuntimeError(f"vector coverage gap: {g_counts=} {a_counts=} {holds=} {early=} {reuse=}")
    print(f"Vector credit oracle: {cycles} edges, grants={sum(g_counts.values())}, "
          f"returns={sum(a_counts.values())}, same slot reuse={reuse}, early returns={early}, "
          f"holds={holds}, scope masks={dict(scopes)}")


if __name__ == "__main__":
    cli = ArgumentParser(description=__doc__)
    cli.add_argument("output",type=Path)
    cli.add_argument("--lanes",type=int,required=True)
    cli.add_argument("--slots",type=int,required=True)
    cli.add_argument("--seed",type=int,required=True)
    cli.add_argument("--cycles",type=int,default=5200)
    args = cli.parse_args()
    trace(args.output,args.cycles,args.lanes,args.slots,args.seed)
