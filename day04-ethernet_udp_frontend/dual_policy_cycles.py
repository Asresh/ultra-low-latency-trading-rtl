"""Cycle-by-cycle shadow-bank and RSS lookup vectors for the flow classifier."""
from dataclasses import replace
from ipaddress import IPv4Address, IPv6Address
from pathlib import Path
import argparse
import random

from dual_flow_policy import Flow, Policy, Rule
from dual_udp_vectors import IP4_DST, IP4_SRC, IP6_DST, IP6_SRC, profiles


def vectors(rows, queues, seed, cycles):
    rng = random.Random(seed)
    oracle = Policy(rows,queues,3)
    wildcard4 = Rule("0.0.0.0/0","0.0.0.0/0",group=(0,1))
    wildcard6 = Rule("::/0","::/0",group=(0,2))
    default = Flow(IPv4Address(IP4_SRC),IPv4Address(IP4_DST),18000,7000,(101,))
    error = False

    def step(index=0, rule=None, *, raw=None, invalid=False, programs=False,
             commits=False, resets=False, flow=default):
        nonlocal error
        fields = (resets,programs,index,(rule.pack() if rule else 0) if raw is None else raw,commits,*flow.pins())
        if resets:
            oracle.reset()
            error = False
            return " ".join(f"{x:x}" for x in (*fields,0,0,0,0,0,0,0))
        match = oracle.lookup(flow)
        fields += (error,match.epoch,match.hit,match.reason==16,match.row,match.queue,match.rss)
        if commits:
            error = not oracle.commit()
        elif programs:
            error = invalid or not oracle.write(index,rule)
        else:
            error = False
        return " ".join(f"{x:x}" for x in fields)

    yield step(resets=True)
    yield step(0,wildcard4,programs=True)
    yield step(1,wildcard6,programs=True)
    yield step(0,replace(wildcard4,group=(1,1)),programs=True)
    yield step(0,wildcard4,raw=wildcard4.pack() | (1 << 143),invalid=True,programs=True)
    yield step(0,wildcard4,raw=wildcard4.pack() | (1 << 363),invalid=True,programs=True)
    yield step(0,wildcard4,raw=wildcard4.pack() | 1,invalid=True,programs=True)
    if rows != 8:
        yield step(7,wildcard4,programs=True)
    yield step(0,replace(wildcard4,drop=True),programs=True,commits=True)
    yield step()
    yield step(commits=True)
    yield step()
    for _ in range(6):
        yield step(commits=True)
    yield step()

    choices = list(profiles().values())+[
        wildcard4,wildcard6,replace(wildcard4,group=(7,2)),replace(wildcard6,group=(6,1)),
        replace(wildcard4,dport=(13,12)),replace(wildcard6,sport=(65535,65535))
    ]
    for cycle in range(cycles):
        if cycle % 277 == 0:
            yield step(resets=True)
        if cycle % 2:
            flow = Flow(IPv4Address(rng.choice((IP4_SRC,"10.21.4.9","10.21.15.9"))),
                        IPv4Address(rng.choice((IP4_DST,"239.32.7.8"))),
                        rng.choice((65535,18007,18000)),rng.randrange(6999,7013),
                        rng.choice(((),(101,),(102,),(311,33))))
        else:
            flow = Flow(IPv6Address(rng.choice((IP6_SRC,"2001:db8:21:4::9","2001:db8:21:7::1"))),
                        IPv6Address(rng.choice((IP6_DST,"ff3e:40:2001:db8::8"))),
                        rng.choice((65535,18007,18000)),rng.randrange(7009,7022),
                        rng.choice(((),(311,),(311,33),(311,34))))
        if rng.randrange(21)==0:
            yield step(commits=True,flow=flow)
        elif rng.randrange(3)==0:
            index, chosen = rng.randrange(8),rng.choice(choices+[None])
            yield step(index,chosen,programs=True,flow=flow)
        else:
            yield step(flow=flow)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("output",type=Path)
    p.add_argument("--rows",type=int,default=8)
    p.add_argument("--queues",type=int,default=8)
    p.add_argument("--seed",type=int,default=4177)
    p.add_argument("--cycles",type=int,default=3500)
    a=p.parse_args()
    rows=list(vectors(a.rows,a.queues,a.seed,a.cycles))
    a.output.write_text("\n".join(rows)+"\n",encoding="ascii")
    print(f"Generated {len(rows)} exact dual-stack policy pin cycles for {a.rows} rows/{a.queues} queues")
