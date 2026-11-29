"""Build independent order and native-association vectors."""
from argparse import ArgumentParser
from collections import Counter
from dataclasses import replace
from pathlib import Path
from random import Random

from position_basis_model import Basis, Book, Command, GEOMETRIES, Ledger, OK, \
    OPEN, FILL, MARK, READ, SEAL, RESTORE


class Fixture:
    def __init__(self, g, seed):
        self.g = g
        self.rng = Random(seed)
        self.ledger = Ledger(g)
        self.script = []
        self.count = Counter()
        self.tag = 0
        self.receipts = 0

    def action(self, kind, amount=0):
        self.script.append(f"{kind:x} {amount:x} 0")

    def request(self, op, book=0, *, epoch=None, seq=None, tag=None, **args):
        info = self.ledger.books[book] if book < self.g.books else Book()
        epoch = info.epoch if epoch is None else epoch
        seq = (0 if op in (MARK, READ) else info.seq) if seq is None else seq
        self.tag = (self.tag+1) % (1 << self.g.tag)
        request = Command(op, book, epoch, seq, self.tag if tag is None else tag, **args)
        pack, status, released, delta, mark = self.ledger.result(request)
        self.script.append(f"0 {request.wire(self.g):x} {pack:x}")
        self.receipts += 1
        self.count[("status", status)] += 1
        if status == OK:
            self.count["basis_releases"] += bool(released)
            self.count["realized_positive"] += delta > 0
            self.count["realized_negative"] += delta < 0
            self.count["mark_positive"] += mark > 0
            self.count["mark_negative"] += mark < 0
        return status

    def barrier(self):
        self.action(3, self.receipts)

    def reset(self):
        self.barrier()
        self.action(4)
        self.ledger.reset()

    def common(self):
        max_seq = self.g.max_seq
        self.request(READ, book=self.g.books)
        self.request(7)
        self.request(READ, seq=1)
        self.request(MARK, epoch=1, price=1)
        self.request(OPEN, epoch=1, seq=max_seq)
        self.request(OPEN, epoch=2)
        self.request(FILL, seq=max_seq-1, qty=1, price=1)
        self.request(FILL, qty=1, price=1)
        self.request(FILL, qty=1, price=1)
        self.request(SEAL)
        self.request(FILL, qty=1, price=1)
        self.request(READ)
        self.request(RESTORE, epoch=2, seed=Basis(short=True))
        self.request(RESTORE, epoch=2, seq=0, seed=self.ledger.books[0].state)
        self.request(MARK, price=0)
        self.request(FILL, qty=1, price=0)
        self.request(FILL, qty=1, price=1, source=5)
        self.reset()

    def average(self):
        self.request(OPEN, epoch=1, seq=20)
        self.request(FILL, price=9, qty=3)
        self.request(FILL, price=10, qty=1)
        self.request(MARK, price=11)
        initial_anchor = self.ledger.books[0].state
        if self.g.books > 1:
            self.request(RESTORE, book=1, epoch=1, seq=0, seed=initial_anchor)
            self.request(FILL, book=1, price=9, qty=2, sell=True, fee=-2)
        self.request(FILL, price=11, qty=1, sell=True)
        initial = self.ledger.books[0].state
        self.barrier()
        self.action(2, 0)
        self.request(FILL, price=7, qty=1, sell=True, fee=-2)
        self.action(1, self.g.basis+self.g.pos+14)
        self.action(2, 1)
        self.request(SEAL)
        saved = self.ledger.books[0].state
        if self.g.books > 1:
            assert self.ledger.books[1].state == saved
        self.request(RESTORE, epoch=2, seq=1, seed=replace(saved, residue=saved.residue+1))
        self.request(RESTORE, epoch=2, seq=1, seed=saved)
        self.request(FILL, price=12, qty=4, sell=True)
        self.request(MARK, price=5)
        self.request(MARK, price=19)
        self.request(FILL, price=21, qty=1)
        self.request(FILL, price=10, qty=1)
        self.request(READ)
        if self.g.books > 1:
            self.request(SEAL, book=1)
            self.request(RESTORE, book=1, epoch=2, seq=0, seed=initial)
            self.request(FILL, book=1, price=7, qty=1, sell=True, fee=-2)
            assert self.ledger.books[1].state == saved
            self.request(FILL, book=1, price=12, qty=2, sell=True)
        self.reset()

    def extremes(self):
        g = self.g
        max_fee = (1 << (g.pnl-1))-1
        minimum = -max_fee-1
        self.request(RESTORE, epoch=1, seed=Basis(realized=minimum))
        self.request(FILL, price=g.max_price, qty=g.max_pos)
        self.request(MARK, price=0)
        self.request(FILL, price=1, qty=g.max_pos, sell=True)
        self.request(READ)
        self.request(FILL, price=1, qty=1)
        self.request(FILL, price=g.max_price, qty=g.max_pos, sell=True)
        self.request(MARK, price=g.max_price)
        self.request(SEAL)
        self.request(RESTORE, epoch=2, seq=0, seed=Basis(fees=minimum))
        self.request(RESTORE, epoch=2, seq=0, seed=Basis(realized=minimum, fees=minimum))
        self.request(FILL, price=1, qty=1, fee=-1)
        self.request(FILL, price=1, qty=1, fee=1)
        self.request(READ)
        self.reset()

    def interrupted(self):
        self.request(OPEN, epoch=1)
        self.request(FILL, price=3, qty=1)
        self.request(FILL, price=2, qty=1)
        self.barrier()
        # Cancel an accepted partial-close divide before the result is available.
        self.action(2, 0)
        self.request(FILL, price=2, qty=1, sell=True)
        self.action(1, 3)
        self.action(5)
        self.receipts -= 1
        self.ledger.reset()
        self.action(2, 1)
        self.request(READ, epoch=1)
        self.reset()

    def linked(self):
        self.request(OPEN, epoch=1, seq=10)
        self.request(OPEN, 1, epoch=1, seq=20)
        self.barrier()
        self.action(2, 0)
        self.request(FILL, tag=0x8041, price=384, qty=2, bps=10000, round_mode=2)
        self.request(FILL, 1, tag=0x8041, price=129, qty=1, sell=True)
        self.action(6, 2)
        self.action(1, 95)
        self.action(2, 1)
        self.request(MARK, price=512)
        self.request(MARK, 1, price=0)
        self.request(FILL, price=512, qty=1, limit_en=1)
        self.request(FILL, price=512, qty=1, bps=20000)
        self.request(FILL, price=512, qty=1)
        self.request(FILL, 1, price=1, qty=1, sell=True, round_mode=2)
        self.request(FILL, price=200, qty=2, sell=True, round_mode=2)
        self.request(FILL, price=512, qty=4, sell=True)
        self.request(FILL, 1, price=256, qty=3)
        self.barrier()
        # Force the native output tag while the original accepted head waits.
        self.action(7, 1)
        self.request(FILL, price=513, qty=1, corrupt=True)
        self.barrier()
        self.action(7, 0)
        self.request(FILL, price=513, qty=1)
        self.request(MARK, price=511)
        self.request(MARK, 1, price=614)
        self.request(SEAL)
        self.request(RESTORE, epoch=2, seed=self.ledger.books[0].state)
        self.request(FILL, price=129, qty=1)
        self.barrier()

        # Reset while both real native calculator lanes still own fills.
        self.action(2, 0)
        self.request(FILL, price=130, qty=1, tag=0x8041)
        self.request(FILL, 1, price=645, qty=2, tag=0x8041)
        self.action(6, 2)
        self.action(8)
        self.receipts -= 2
        self.ledger.reset()
        self.action(2, 1)
        self.request(READ, epoch=2)
        self.barrier()

    def traffic(self, cycles):
        g, rng = self.g, self.rng
        for book in range(g.books):
            self.request(OPEN, book, epoch=1, seq=0)
        for index in range(cycles):
            book = rng.randrange(g.books)
            state = self.ledger.books[book]
            if index and index % 130 == 0:
                self.reset()
                for key in range(g.books):
                    self.request(OPEN, key, epoch=1)
                state = self.ledger.books[book]
            candidate = rng.randrange(16)
            if state.epoch == (1 << g.epoch)-1:
                self.reset()
                for key in range(g.books):
                    self.request(OPEN, key, epoch=1)
                state = self.ledger.books[book]
            if candidate == 0 or state.exhausted:
                self.request(SEAL, book)
                self.request(RESTORE, book, epoch=state.epoch+1, seq=0, seed=state.state)
            elif candidate == 1:
                self.request(READ, book, epoch=0)
            elif candidate <= 4:
                self.request(MARK, book, price=rng.randint(0, min(g.max_price, 1024)))
            else:
                price, qty = rng.randint(1, min(g.max_price, 1024)), rng.randint(1, min((1 << g.qty)-1, 16))
                options = {"bps": rng.choice((0, 200, 1000)), "round_mode": rng.randrange(3)} if g.bridge else {
                    "fee": rng.choice((-2, -1, 0, 1, 4)),
                }
                self.request(FILL, book, price=price, qty=qty, sell=bool(rng.randrange(2)), **options)
        self.barrier()


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("params", "build"))
    parser.add_argument("output", nargs="?", type=Path)
    parser.add_argument("--profile", choices=GEOMETRIES, default="main")
    parser.add_argument("--seed", type=int, default=7189)
    parser.add_argument("--events", type=int, default=180)
    parser.add_argument("--wave", action="store_true")
    args = parser.parse_args()
    g = GEOMETRIES[args.profile]
    if args.action == "params":
        print(" ".join(f"-Ptb_position_basis.{name}={value}" for name, value in g.parameters().items()))
        return
    fixture = Fixture(g, args.seed)
    if g.bridge:
        fixture.linked()
    elif args.wave:
        fixture.average()
    else:
        fixture.common()
        if args.profile != "tiny":
            fixture.average()
        if args.profile == "extreme":
            fixture.extremes()
        fixture.interrupted()
    if not args.wave:
        if g.bridge:
            fixture.reset()
        fixture.traffic(args.events)
    fixture.barrier()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text("\n".join(fixture.script)+"\n", encoding="ascii")
    print(f"{args.profile}: {fixture.receipts} model receipts, "
          f"{dict(sorted((str(k), v) for k,v in fixture.count.items()))}")


if __name__ == "__main__":
    main()
