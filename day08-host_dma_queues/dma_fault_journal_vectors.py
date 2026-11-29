"""Emit independent cycle-exact vectors for passive DMA fault journals."""

from argparse import ArgumentParser
from collections import Counter, deque
from dataclasses import dataclass
from pathlib import Path
from random import Random


def pack(*fields):
    word = 0
    for value, width in fields:
        assert 0 <= value < 1 << width
        word = (word << width) | value
    return word


@dataclass(frozen=True)
class Dimensions:
    banks: int
    depth: int
    sequence: int = 3
    loss: int = 3

    @property
    def bank_width(self):
        return max(1, (self.banks - 1).bit_length())

    @property
    def event_width(self):
        return 282 + self.bank_width

    @property
    def domains(self):
        return 2 * (self.banks + 1)


@dataclass(frozen=True)
class Command:
    op: int
    fabric: bool
    write: bool
    bank: int
    run: int
    sequence: int

    def word(self, g):
        return pack((1, 1), (self.op, 2), (self.fabric, 1), (self.write, 1),
                    (self.bank, g.bank_width), (self.run, 32), (self.sequence, g.sequence))

    def source(self, g):
        if self.fabric and self.bank != 0 or not self.fabric and self.bank >= g.banks:
            return None
        return 2 * (g.banks if self.fabric else self.bank) + self.write


@dataclass(frozen=True)
class Event:
    fabric: bool
    bank: int
    data: int

    def source(self, g, axis):
        return 2 * (g.banks if self.fabric or self.bank >= g.banks else self.bank) + axis


class Recorder:
    def __init__(self, dims):
        self.g = dims
        self.reset(0)

    def reset(self, run):
        self.run = run
        self.rows = [deque() for _ in range(self.g.domains)]
        self.sequences = [0] * self.g.domains
        self.dropped = [0] * self.g.domains
        self.held = 0

    def status(self, ctl):
        g = self.g
        domain = ctl.source(g)
        usable = domain is not None and ctl.run == self.run and self.run != 0
        queue = self.rows[domain] if usable else ()
        head, value = queue[0] if queue else (0, 0)
        lost = self.dropped[domain] if usable else 0
        exhausted = usable and self.sequences[domain] == (1 << g.sequence) - 1
        if domain is None:
            code = 1
        elif not usable:
            code = 2
        elif ctl.op > 2 or bool(ctl.sequence) != (ctl.op == 1):
            code = 3
        elif ctl.op == 2:
            code = 0
        elif not queue:
            code = 4
        elif ctl.op == 1 and ctl.sequence != head:
            code = 5
        else:
            code = 0
        word = pack((1, 1), (code, 3), (ctl.op, 2), (ctl.fabric, 1), (ctl.write, 1),
                    (ctl.bank, g.bank_width), (self.run, 32), (head, g.sequence),
                    (len(queue), g.depth.bit_length()), (lost, g.loss), (bool(exhausted), 1),
                    (value if code == 0 and ctl.op != 2 else 0, g.event_width))
        if code == 0 and ctl.op == 1:
            queue.popleft()
        return code, word

    def record(self, axis, event):
        domain = event.source(self.g, axis)
        queue = self.rows[domain]
        if len(queue) >= self.g.depth or self.sequences[domain] == (1 << self.g.sequence) - 1:
            self.dropped[domain] = min(self.dropped[domain] + 1, (1 << self.g.loss) - 1)
            return False
        self.sequences[domain] += 1
        queue.append((self.sequences[domain], event.data))
        return True

    def masks(self):
        present = sum(bool(queue) << i for i, queue in enumerate(self.rows))
        overflow = sum(bool(lost) << i for i, lost in enumerate(self.dropped))
        exhausted = sum((last == (1 << self.g.sequence) - 1) << i for i, last in enumerate(self.sequences))
        return present, overflow, exhausted


def generate(path, g, cycles, seed):
    rng, model, codes = Random(seed), Recorder(g), Counter()
    ctl = None
    overlaps = replacements = 0
    with path.open("w", encoding="ascii") as stream:
        for cycle in range(cycles):
            offset = cycle % 373
            reset = offset == 0
            run = cycle // 373 + 1
            ready = offset < 45 or rng.randrange(4) != 0
            event = [None, None]
            for axis in range(2):
                if 0 < offset < 20:
                    event[axis] = Event(False, 0, (axis + 1) * 100 + offset)
                elif offset >= 45 and rng.randrange(3):
                    event[axis] = Event(rng.randrange(5) == 0, rng.randrange(g.banks), rng.getrandbits(g.event_width))
            if reset:
                ctl = None
            elif ctl is None:
                if offset < 20:
                    queue = model.rows[0]
                    if offset <= g.depth + 1:
                        ctl = Command(2, False, False, 0, run, 0)
                    elif queue:
                        ctl = Command(1, False, False, 0, run, queue[0][0])
                elif rng.randrange(6) != 0:
                    axis = rng.randrange(2)
                    bank = rng.randrange(g.banks + 1)
                    fabric = bank == g.banks
                    selected = 2 * bank + axis
                    queue = model.rows[selected]
                    op = rng.choice((0, 1, 1, 2, 3))
                    seq = (queue[0][0] if queue and rng.randrange(4) else rng.randrange(1, 1 << g.sequence))
                    invalid = rng.randrange(19) == 0
                    ctl = Command(op, fabric or invalid,  bool(axis), (1 if invalid and g.bank_width else 0)
                                  if fabric or invalid else bank, run if rng.randrange(10) else run + 1,
                                  (seq if op == 1 else 0))
            ctl_ready = not reset and (not model.held or ready)
            masks = (0, 0, 0) if reset else model.masks()
            words = [pack((1, 1), (item.fabric, 1), (item.bank, g.bank_width), (item.data, g.event_width))
                     if item else 0 for item in event]
            fields = (reset, run, ready, *(words), ctl.word(g) if ctl else 0, ctl_ready,
                      0 if reset else model.held, *masks)
            print(" ".join(f"{value:x}" for value in fields), file=stream)
            if reset:
                model.reset(run)
                continue
            if ctl_ready:
                model.held = 0
                if ctl:
                    domain = ctl.source(g)
                    was_full = domain is not None and len(model.rows[domain]) == g.depth
                    code, model.held = model.status(ctl)
                    codes[code] += 1
                    if was_full and code == 0 and ctl.op == 1 and event[0] and event[0].source(g, 0) == domain:
                        replacements += 1
                    ctl = None
            stored = [model.record(axis, item) for axis, item in enumerate(event) if item]
            overlaps += len(stored) == 2 and all(stored)
    assert set(codes) == set(range(6)) and overlaps and replacements
    print(f"DMA journal oracle: {cycles} cycles, {dict(codes)}, {overlaps} paired writes, {replacements} full replacements")


if __name__ == "__main__":
    p = ArgumentParser(description=__doc__)
    p.add_argument("path", type=Path)
    p.add_argument("--banks", type=int, default=3)
    p.add_argument("--depth", type=int, default=3)
    p.add_argument("--seed", type=int, default=82931)
    p.add_argument("--cycles", type=int, default=2600)
    args = p.parse_args()
    generate(args.path, Dimensions(args.banks, args.depth), args.cycles, args.seed)
