"""Exact rolling latency scoreboard from native report and cut transfers."""

from argparse import ArgumentParser
from collections import Counter, deque
from dataclasses import dataclass
from pathlib import Path
from random import Random


U64 = (1 << 64) - 1
RESET_PATH = (0, 7, U64)
TEST_PATH = 0x010203


def pack(*fields):
    result = 0
    for value, width in fields:
        assert 0 <= value < (1 << width)
        result = (result << width) | int(value)
    return result


@dataclass(frozen=True)
class Report:
    status: int
    path: int
    duration: int
    tag: int

    def wire(self):
        group, probes = divmod(self.path, 1 << 16)
        return pack((self.status, 3), (group, 8), (self.tag, 16),
                    (probes, 16), (0, 149), (self.duration, 64), (0, 64))


@dataclass(frozen=True)
class Cut:
    epoch: int
    tag: int
    tick: int
    profile: tuple[int, int, int]

    def wire(self, width):
        path, wild, limit = self.profile
        return pack((self.epoch, width), (self.tag, 16), (self.tick, 64),
                    (path, 24), (wild, 3), (limit, 64))


class Window:
    def __init__(self, depth, counter_width, epoch_width):
        self.samples = deque(maxlen=depth)
        self.counter_limit = (1 << counter_width) - 1
        self.epoch_limit = (1 << epoch_width) - 1
        self.epoch_width = epoch_width
        self.counter_width = counter_width
        self.count_width = depth.bit_length()
        self.reset()

    def reset(self):
        self.samples.clear()
        self.seen = 0
        self.profile = RESET_PATH
        self.epoch = 0
        self.reply = 0

    def observe(self, report):
        path, wild, _ = self.profile
        constrained = sum(0xff << (8 * index) for index in range(3) if not wild & (1 << index))
        if report.status == 1 and ((report.path ^ path) & constrained) == 0:
            self.samples.append(report.duration)
            self.seen += 1

    def cut(self, command):
        status = 1 if command.epoch != self.epoch else 2 if self.epoch == self.epoch_limit else 0
        path, wild, limit = self.profile
        values = sorted(self.samples) if status == 0 else []
        retained = len(values)
        seen = self.seen if status == 0 else 0
        evicted = seen - retained
        ranks = [values[index - 1] for index in
                 (1, (50 * retained + 99) // 100, (95 * retained + 99) // 100, retained)] if values else [0] * 4
        self.reply = pack(
            (1, 1), (status, 2), (self.epoch, self.epoch_width), (command.tag, 16),
            (command.tick, 64), (path, 24), (wild, 3), (limit, 64),
            (retained, self.count_width), (sum(x > limit for x in values), self.count_width),
            (min(seen,self.counter_limit), self.counter_width), (min(evicted,self.counter_limit), self.counter_width),
            (max(seen,evicted) > self.counter_limit, 1), *((value,64) for value in ranks))
        if status == 0:
            self.epoch += 1
            self.profile = command.profile
            self.seen = 0
            self.samples.clear()
        return status


def directed():
    # The first close enrolls a specific path. The second rolls a full window
    # on an overrun edge. Its reply blocks a third close while samples keep flowing.
    yield True, None, None, False
    yield False, None, Cut(0, 0x60, 1, (TEST_PATH, 0, 10)), True
    values = (9, 30, 8, 8, 11, 5, 10, 12, 3, 16, 7, 12, 13)
    for index, ticks in enumerate(values):
        close = Cut(1, 0x61, 0x1234, (0,7,8)) if index == 12 else None
        report = Report(1, TEST_PATH ^ (1 if index == 2 else 0), ticks, index)
        yield False, report, close, index < 12
    next_cut = Cut(2, 0x62, 0x1240, (TEST_PATH,0,9))
    for index in range(9):
        report = Report(1 if index != 4 else 2, TEST_PATH ^ (1 if index == 3 else 0),
                        (index * 7) % 17, index + 16)
        yield False, report, next_cut if index >= 2 else None, index == 7
        if index == 7:
            next_cut = None
    yield False, Report(1,TEST_PATH,14,25), Cut(0, 0x63, 0x1241, RESET_PATH), True
    yield False, Report(1,TEST_PATH,9,26), Cut(3, 0x64, 0x1242, RESET_PATH), True
    yield False, None, None, True
    # At depth 24 the P95 rank is 23, distinct from the maximum.
    for index in range(1,25):
        command = Cut(4, 0x65, 0x1243, RESET_PATH) if index == 24 else None
        yield False, Report(1,TEST_PATH,index,26+index), command, True
    yield False, None, None, True


def build(path, depth, counter_width, epoch_width, cycles, seed):
    oracle = Window(depth,counter_width,epoch_width)
    rng = Random(seed)
    stats = Counter()
    pending = None
    next_close = 0
    scenario = list(directed())
    total = cycles + len(scenario)
    with path.open("w") as dst:
        for index in range(total):
            if index < len(scenario):
                reset, report, cut, ready = scenario[index]
            else:
                reset = index % 997 == 0
                ready = rng.randrange(5) > 1 and index % 43 < 35
                status = 1 if rng.randrange(5) else rng.choice((0,2,3,4,5,6,7))
                key = TEST_PATH if rng.randrange(5) else TEST_PATH ^ (1 << (8*rng.randrange(3)))
                report = None if rng.randrange(10) == 0 else Report(
                    status,key,rng.choice((0,7,9,10,200,U64,rng.randrange(1<<50))),index & 0xffff)
                if reset:
                    pending = None
                if pending is None and index >= next_close and not reset:
                    epoch = oracle.epoch if rng.randrange(6) else oracle.epoch ^ 1
                    pending = Cut(epoch,index & 0xffff,rng.getrandbits(64),
                                  (TEST_PATH,rng.randrange(8),rng.choice((0,8,10,U64))))
                    next_close = index + rng.randint(10,105)
                cut = pending

            if reset:
                oracle.reset()
            cut_ready = not reset and (not oracle.reply or ready)
            row = (reset, report is not None, report.wire() if report is not None else 0,
                   cut is not None, cut.wire(epoch_width) if cut is not None else 0,
                   ready, cut_ready, oracle.epoch, oracle.reply)
            dst.write(" ".join(f"{int(value):x}" for value in row) + "\n")
            if reset:
                continue
            if oracle.reply and not ready:
                stats["held"] += 1
            if cut_ready:
                oracle.reply = 0
            before_seen = oracle.seen
            if report is not None:
                oracle.observe(report)
            stats["tracked"] += oracle.seen - before_seen
            if cut_ready and cut is not None:
                stats[f"status-{oracle.cut(cut)}"] += 1
                if index >= len(scenario):
                    pending = None
    print(f"Window depth={depth}: {total} oracle cycles, {dict(stats)}")


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--depth", type=int, default=7)
    parser.add_argument("--counter-width", type=int, default=4)
    parser.add_argument("--epoch-width", type=int, default=4)
    parser.add_argument("--seed", type=int, default=60871)
    parser.add_argument("--cycles", type=int, default=3800)
    args = parser.parse_args()
    build(args.output,args.depth,args.counter_width,args.epoch_width,args.cycles,args.seed)


if __name__ == "__main__":
    main()
