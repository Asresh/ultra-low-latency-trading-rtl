"""Independent order-reservation oracle and exact ready/valid pin vectors."""

from argparse import ArgumentParser
from collections import Counter
from dataclasses import dataclass
from pathlib import Path
from random import Random


GROUP_W, PRICE_W, QTY_W = 4, 12, 8


def bits(fields):
    packed = 0
    for value, width in fields:
        assert 0 <= value < 1 << width
        packed = (packed << width) | int(value)
    return packed


@dataclass(frozen=True)
class Candidate:
    slot: int
    instrument: int
    venue: int
    group: int
    ask: int
    price: int
    quantity: int
    tag: int

    @property
    def scope(self):
        return (self.instrument, self.venue, self.group)

    def fields(self, slot_width):
        return ((self.slot,slot_width),(self.instrument,2),(self.venue,2),(self.group,GROUP_W),
                (self.ask,1),(self.price,PRICE_W),(self.quantity,QTY_W),(self.tag,16))


@dataclass(frozen=True)
class Evidence:
    op: int
    slot: int
    generation: int

    def fields(self, slot_width, gen_width):
        return ((self.op,2),(self.slot,slot_width),(self.generation,gen_width))


@dataclass
class Outstanding:
    candidate: Candidate
    token: int
    confirmed: bool = False


class Guard:
    def __init__(self, slots, gen_width):
        self.slots = slots
        self.gen_width = gen_width
        self.slot_width = slots.bit_length()
        self.maximum_token = (1 << gen_width) - 1
        self.reset()

    def reset(self):
        self.book = {}
        self.tokens = [0] * self.slots
        self.admission = self.evidence = 0

    def apply(self, evidence):
        row = self.book.get(evidence.slot)
        prior = 0 if row is None else 2 if row.confirmed else 1
        after = prior
        if evidence.slot >= self.slots:
            result = 1
        elif row is None or evidence.generation != row.token:
            result = 2
        elif evidence.op == 0 and not row.confirmed:
            row.confirmed = True
            after, result = 2, 0
        elif (evidence.op, row.confirmed) in ((1,False),(2,True)):
            del self.book[evidence.slot]
            after, result = 0, 0
        else:
            result = 3
        self.evidence = bits(((1,1),(result,2),*evidence.fields(self.slot_width,self.gen_width),
                              (prior,2),(after,2)))
        return result

    def reserve(self, order):
        blocker = None
        token = 0
        if order.slot >= self.slots or order.instrument >= 3 or order.venue >= 2 or not order.quantity:
            code = 1
        elif order.slot in self.book:
            code = 2
        elif self.tokens[order.slot] == self.maximum_token:
            code = 3
        else:
            for slot, row in sorted(self.book.items()):
                opposing = row.candidate
                if opposing.scope != order.scope or opposing.ask == order.ask:
                    continue
                ask, bid = (order,opposing) if order.ask else (opposing,order)
                if bid.price >= ask.price:
                    blocker = row
                    break
            code = 4 if blocker else 0
            if blocker is None:
                self.tokens[order.slot] += 1
                token = self.tokens[order.slot]
                self.book[order.slot] = Outstanding(order,token)
        self.admission = bits(((1,1),(code,3),*order.fields(self.slot_width),(token,self.gen_width),
                              (blocker.candidate.slot if blocker else self.slots,self.slot_width),
                              (blocker.token if blocker else 0,self.gen_width),
                              (blocker.candidate.price if blocker else 0,PRICE_W),
                              (blocker.confirmed if blocker else 0,1)))
        return code


def directed(slots):
    def order(slot, ask, price, tag, venue=0, group=2):
        return Candidate(slot % slots,1,venue,group,ask,price,7,tag)

    equality = order(1,1,100,0x21)
    yield True,None,None,False,False
    yield False,order(0,0,100,0x20),None,False,True
    yield False,None,None,False,True
    yield False,equality,None,False,True
    yield False,equality,None,True,True
    yield False,order(1,1,99,0x22),Evidence(0,0,1),True,False
    yield False,order(1,1,100,0x23),Evidence(2,0,0),True,True
    yield False,order(1,1,100,0x24),Evidence(2,0,1),True,True
    yield False,order(0,0,99,0x25),Evidence(2,0,1),True,True
    yield False,order(2,0,100,0x26),None,True,True
    yield False,order(2,0,100,0x27,venue=1),None,True,True
    yield False,order(3,0,100,0x28,group=5),Evidence(0,1 % slots,1),True,True
    yield False,order(1,0,100,0x29),Evidence(2,1 % slots,1),True,True
    yield False,order(1,1,100,0x2a),Evidence(1,1 % slots,2),True,True
    yield False,None,Evidence(3,slots,1),True,True
    yield False,Candidate(slots,0,0,0,0,0,0,0x2b),None,True,True
    yield False,None,None,True,True


def build(path, slots, gen_width, seed, cycles):
    oracle = Guard(slots,gen_width)
    rng = Random(seed)
    summary = Counter()
    scenario = list(directed(slots))
    candidate = proof = None
    with path.open("w") as out:
        for edge in range(cycles + len(scenario)):
            in_scenario = edge < len(scenario)
            if in_scenario:
                reset, candidate, proof, admit_ready, proof_ready = scenario[edge]
            else:
                reset = edge % 151 == 0
                admit_ready, proof_ready = rng.randrange(5) > 1, rng.randrange(7) > 2
                if reset:
                    candidate = proof = None
                elif candidate is None and rng.randrange(10) < 6:
                    choose = rng.randrange
                    candidate = Candidate(choose(slots+1),choose(4) if choose(10)==0 else 1,
                                          choose(3) if choose(8)==0 else choose(2),choose(3),
                                          choose(2),rng.choice((0,99,100,101,4095)),
                                          choose(8),edge & 0xffff)
                if proof is None and not reset and rng.randrange(10) < 8:
                    slot = rng.choice(tuple(oracle.book)) if oracle.book and rng.randrange(5) else rng.randrange(slots+1)
                    row = oracle.book.get(slot)
                    if row and rng.randrange(5):
                        op = 2 if row.confirmed else rng.randrange(2)
                        proof = Evidence(op,slot,row.token)
                    else:
                        proof = Evidence(rng.randrange(4),slot,rng.randrange(1<<gen_width))

            if reset:
                oracle.reset()
            sr = not reset and (not oracle.admission or admit_ready)
            er = not reset and (not oracle.evidence or proof_ready)
            active = sum(1 << slot for slot in oracle.book)
            live = sum(1 << slot for slot,row in oracle.book.items() if row.confirmed)
            words = (reset, candidate is not None, bits(candidate.fields(oracle.slot_width)) if candidate else 0,
                     proof is not None, bits(proof.fields(oracle.slot_width,gen_width)) if proof else 0,
                     admit_ready, proof_ready, sr, er, oracle.admission, oracle.evidence, active, live)
            out.write(" ".join(f"{int(word):x}" for word in words) + "\n")
            if sr:
                oracle.admission = 0
            if er:
                oracle.evidence = 0
            if proof and er:
                summary[f"proof-{oracle.apply(proof)}"] += 1
                proof = None
            if candidate and sr:
                summary[f"admit-{oracle.reserve(candidate)}"] += 1
                candidate = None
    print(f"Self-match slots={slots}, {cycles+len(scenario)} cycles, {dict(summary)}")


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("out",type=Path)
    parser.add_argument("--slots",type=int,default=4)
    parser.add_argument("--gen-width",type=int,default=3)
    parser.add_argument("--seed",type=int,default=50315)
    parser.add_argument("--cycles",type=int,default=3300)
    args = parser.parse_args()
    build(args.out,args.slots,args.gen_width,args.seed,args.cycles)


if __name__ == "__main__":
    main()
