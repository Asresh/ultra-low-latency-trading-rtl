"""Generate independent close-statement comparisons and protocol fixtures."""

from argparse import ArgumentParser
from dataclasses import dataclass, replace
from pathlib import Path
from random import Random


def pack(parts):
    result = 0
    for value, width in parts:
        result = (result << width) | (value & ((1 << width) - 1))
    return result


@dataclass(frozen=True)
class Geometry:
    namespaces: int
    slots: int

    @property
    def count(self):
        return self.slots.bit_length()

    @property
    def position(self):
        return 25 + self.count

    @property
    def cash(self):
        return 57 + self.count


@dataclass(frozen=True)
class Balance:
    epoch: int
    position: int
    cash: int
    opened: int

    def word(self, g):
        return pack(((self.epoch, 16), (self.position, g.position),
                     (self.cash, g.cash), (self.opened, g.count)))

    def compare(self, statement):
        ours = (self.epoch, self.position, self.cash, self.opened)
        theirs = (statement.epoch, statement.position, statement.cash, statement.opened)
        field_mask = sum(1 << bit for bit, (a, b) in enumerate(reversed(list(zip(ours, theirs)))) if a != b)
        return field_mask, statement.position - self.position, statement.cash - self.cash


def choose_signed(rng, width):
    limit = 1 << (width - 1)
    if rng.randrange(3) == 0:
        return rng.choice((-limit, -1, 0, 1, limit - 1))
    return rng.randrange(-limit, limit)


class Tape:
    def __init__(self, path, geometry):
        self.stream = path.open("w", encoding="ascii")
        self.g = geometry
        self.revision = 0
        self.last_id = 0

    def write(self, op, *operands):
        assert len(operands) <= 6
        fields = (op, *operands, *((0,) * (6 - len(operands))))
        self.stream.write(" ".join(f"{field:x}" for field in fields) + "\n")

    def publish(self, revision, quiet, ledger):
        g = self.g
        self.revision = revision
        fields = ((16, "epoch"), (g.position, "position"), (g.cash, "cash"), (g.count, "opened"))
        vectors = [pack((getattr(row, name), width) for row in reversed(ledger)) for width, name in fields]
        self.write(1, revision, quiet, *vectors)

    def request(self, ident, revision):
        self.write(2, ident, revision)

    def row(self, ident, namespace, balance):
        self.write(3, ident, namespace, balance.word(self.g))

    def seal(self, ident, abort=False):
        self.write(4, ident, abort)

    def detail(self, ident, namespace, native, statement, last):
        g = self.g
        mask, position, cash = native.compare(statement)
        self.write(5, ident, namespace, native.word(g), statement.word(g),
                   pack(((position, g.position + 1), (cash, g.cash + 1), (mask, 4), (last, 1))),
                   (ident + namespace) % 6)
        return bool(mask)

    def done(self, ident, revision, status, seen=0, mismatch=0, authorized=False):
        self.write(6, ident, revision, status, seen, mismatch, authorized)


def work_item(rng, tape, flavor):
    g = tape.g
    revision = tape.revision + 1
    truth = [Balance(rng.randrange(65536), choose_signed(rng, g.position),
                     choose_signed(rng, g.cash), rng.randrange(g.slots + 1))
             for _ in range(g.namespaces)]
    reported = truth.copy()
    if flavor == 1:
        n = rng.randrange(g.namespaces)
        truth[n] = Balance(0, -(1 << (g.position - 1)), (1 << (g.cash - 1)) - 1, 0)
        reported[n] = Balance(65535, (1 << (g.position - 1)) - 1, -(1 << (g.cash - 1)), g.slots)
        if g.namespaces > 1:
            neighbor = (n + 1) % g.namespaces
            reported[neighbor] = replace(truth[neighbor], cash=truth[neighbor].cash ^ 1)
    ident = tape.last_id if flavor == 4 else tape.last_id + 1
    tape.last_id = ident
    tape.publish(revision, flavor != 3, truth)
    tape.request(ident, revision - (flavor == 2))
    if flavor in (2, 3, 4):
        tape.done(ident, revision, {2: 2, 3: 3, 4: 1}[flavor])
        return

    order = list(range(g.namespaces))
    rng.shuffle(order)
    if flavor == 5:
        order.pop()
    for n in order:
        tape.row(ident, n, reported[n])
    seen = sum(1 << n for n in order)
    if flavor == 6:
        n = rng.choice(order)
        tape.row(ident, n, replace(reported[n], epoch=reported[n].epoch ^ 1))
    if flavor == 13:
        tape.row(ident, g.namespaces, reported[0])
    if flavor == 14:
        tape.row(ident - 1, 0, reported[0])
    if flavor == 8:
        tape.publish(revision + 1, True, truth)
    if flavor == 10:
        tape.publish(revision, False, truth)
        tape.publish(revision, True, truth)
    tape.seal(ident - (flavor == 12), flavor == 7)
    if flavor in (5, 6, 7, 12, 13, 14):
        tape.done(ident, revision, {5: 5, 6: 4, 7: 6, 12: 4, 13: 4, 14: 4}[flavor], seen)
        return

    mismatch = 0
    spike = rng.randrange(g.namespaces)
    for n in range(g.namespaces):
        if flavor == 9 and n == spike:
            tape.publish(revision + 1, True, truth)
        if tape.detail(ident, n, truth[n], reported[n], n == g.namespaces - 1):
            mismatch |= 1 << n
    if flavor == 11:
        # The exact verdict is already pending when the live revision changes.
        tape.publish(revision + 1, True, truth)
    status = 7 if flavor in (8, 9, 10) else 9 if mismatch else 0
    tape.done(ident, revision, status, seen, mismatch, status == 0 and flavor != 11)


def generate(path, g, seed, trials):
    rng = Random(seed)
    tape = Tape(path, g)
    tape.write(0)
    for index in range(trials):
        work_item(rng, tape, index % 15)
    exhausted = 4095
    tape.publish(exhausted, True, [Balance(0, 0, 0, 0)] * g.namespaces)
    tape.request(tape.last_id + 1, exhausted)
    tape.done(tape.last_id + 1, exhausted, 8)
    tape.stream.close()


if __name__ == "__main__":
    cli = ArgumentParser(description=__doc__)
    cli.add_argument("path", type=Path)
    cli.add_argument("--namespaces", type=int, default=3)
    cli.add_argument("--slots", type=int, default=12)
    cli.add_argument("--seed", type=int, default=172409)
    cli.add_argument("--trials", type=int, default=210)
    args = cli.parse_args()
    generate(args.path, Geometry(args.namespaces, args.slots), args.seed, args.trials)
