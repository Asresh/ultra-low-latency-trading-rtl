"""Independent deque-based model of the passive observation capture stream."""
from __future__ import annotations

import argparse
from collections import deque
from dataclasses import dataclass
from pathlib import Path
import random


MASK64 = (1 << 64) - 1
HEADER_MAGIC = 0x4C4F423101
COMPLETE, DEADLINE, EPOCH, CONFIGURATION = range(4)
SEEN, WRITTEN, DISABLED, STALE, BLOCKED, BOUNDARY, FILTERED, MISSED, OVERWRITTEN, FROZEN = range(10)


@dataclass(frozen=True)
class Policy:
    enabled: bool
    key: int
    mask: int
    pre: int
    post: int
    lifetime: int

    def valid(self, depth):
        return (self.pre + self.post < depth and self.lifetime < 1 << 63
                and (self.post == 0 or self.lifetime != 0))

    def selects(self, word):
        native_key = ((word >> 96) & 1) << 32 | ((word >> 64) & 0xFF) << 24
        native_key |= ((word >> 72) & 0xFFFFFF)
        return (native_key & self.mask) == (self.key & self.mask)


@dataclass(frozen=True)
class Cycle:
    now: int
    active: bool = True
    epoch: int = 0
    word: int | None = None
    policy: Policy | None = None
    ready: bool = False
    reset: bool = False


@dataclass
class Window:
    epoch: int
    generation: int
    seq: int
    tick: int
    prehistory: list
    trigger: int
    following: list

    def serialize(self, identifier, reason):
        header = (HEADER_MAGIC << 280) | (reason << 272) | (self.epoch << 264)
        header |= self.generation << 224 | self.seq << 160 | self.tick << 96
        header |= len(self.prehistory) << 80 | len(self.following) << 64 | identifier
        items = self.prehistory + [self.trigger] + self.following
        return deque([(1, 0, header)] + [(0, int(i == len(items)-1), word)
                                        for i, word in enumerate(items)])


class Recorder:
    def __init__(self, depth):
        self.depth = depth
        self.clear()

    def clear(self):
        self.generation = 0
        self.policy = Policy(False, 0, 0, 0, 0, 0)
        self.error = False
        self.epoch = 0
        self.counters = [0] * 10
        self.prehistory = deque()
        self.window = None
        self.frozen = deque()

    def output(self, cycle):
        first, last, data = self.frozen[0][0] if self.frozen else (0, 0, 0)
        return (bool(self.frozen), first, last, data,
                sum(value << (64 * i) for i, value in enumerate(self.counters)),
                self.error, self.generation, self.policy.enabled and cycle.active,
                self.window is not None, len(self.frozen))

    def observe(self, cycle):
        if cycle.reset:
            self.clear()
            return 0, 0, 0, 0, 0, 0, 0, 0, 0, 0

        result = self.output(cycle)
        available = len(self.frozen) < 2
        if cycle.ready and self.frozen:
            consumed = self.frozen[0].popleft()
            if consumed[1]:
                self.frozen.popleft()
        self.error = bool(cycle.policy and not cycle.policy.valid(self.depth))
        policy_change = cycle.policy is not None and not self.error
        age = (cycle.now - self.window.tick) & MASK64 if self.window else 0
        reason = None
        if self.epoch != cycle.epoch or not cycle.active:
            reason = EPOCH
        elif policy_change:
            reason = CONFIGURATION
        elif self.window and age >= self.policy.lifetime:
            reason = DEADLINE
        self.epoch = cycle.epoch

        if cycle.word is not None:
            self.collect(cycle, reason, available)
        if self.window and (reason is not None or len(self.window.following) == self.policy.post):
            frozen = self.window.serialize(self.counters[FROZEN], reason if reason is not None else COMPLETE)
            self.frozen.append(frozen)
            self.counters[FROZEN] += 1
            self.window = None
            self.prehistory.clear()
        if reason is not None:
            self.prehistory.clear()
        if policy_change:
            self.policy = cycle.policy
            self.generation += 1
        return result

    def collect(self, cycle, reason, available):
        seq = self.counters[SEEN]
        self.counters[SEEN] += 1
        hit = self.policy.selects(cycle.word)
        if not self.policy.enabled or not cycle.active:
            self.counters[DISABLED] += 1
        elif cycle.word >> 120 != cycle.epoch:
            self.counters[STALE] += 1
        elif reason is not None:
            self.counters[BOUNDARY] += 1
        elif not available:
            self.counters[BLOCKED] += 1
            self.counters[MISSED] += hit
        elif not self.window and not hit and not self.policy.pre:
            self.counters[FILTERED] += 1
        else:
            self.counters[WRITTEN] += 1
            item = seq << 256 | cycle.now << 192 | cycle.word << 64
            if self.window:
                self.window.following.append(item)
            elif hit:
                self.window = Window(cycle.epoch, self.generation, seq, cycle.now,
                                     list(self.prehistory), item, [])
            else:
                if len(self.prehistory) == self.policy.pre:
                    self.counters[OVERWRITTEN] += 1
                    self.prehistory.popleft()
                self.prehistory.append(item)


def observation(epoch, tag, tick, probe=0, class_id=1, end=0):
    return epoch << 120 | end << 96 | class_id << 88 | tag << 72 | probe << 64 | tick


def generate(depth, seed, random_count):
    rng = random.Random(seed)
    now = MASK64 - 8
    pattern = 0xA5
    wrap_probe = observation(0, pattern, now)

    def step(**inputs):
        nonlocal now
        now = (now + 1) & MASK64
        return Cycle(now, **inputs)

    yield step(reset=True)
    yield step(policy=Policy(True, pattern, 0xFFFF, depth-1, 0, 0))
    for tag in (1, 2, 3, 4, pattern, pattern, 0xFA, pattern, pattern):
        yield step(word=observation(0, tag, now))
    yield step(policy=Policy(True, 0, 0, depth, 0, 0))
    yield step(policy=Policy(True, 0, 0, 0, 0, 1 << 63))
    for _ in range(depth+4):
        yield step(ready=True)
    now = MASK64-4
    yield step(policy=Policy(True, pattern, 0xFFFF, 0, 1, 6))
    yield step(word=wrap_probe)
    for _ in range(7):
        yield step()
    yield step(word=observation(0, pattern, now))
    yield step(epoch=1, word=observation(1, pattern, now))
    yield step(epoch=1, word=observation(0, pattern, now))
    for _ in range(8):
        yield step(epoch=1, ready=True)
    yield step(epoch=1, policy=Policy(True, pattern, 0xFFFF, 0, 1, 12))
    yield step(epoch=1, word=observation(1, pattern, now))
    yield step(epoch=1, policy=Policy(True, pattern, 0xFFFF, 0, 0, 0))
    yield step(epoch=1, word=observation(1, 0, now))
    for _ in range(6):
        yield step(epoch=1, ready=True)

    epoch = 1
    for _ in range(random_count):
        if rng.randrange(111) == 0:
            yield step(reset=True, epoch=epoch)
        if rng.randrange(67) == 0:
            epoch = (epoch + 1) % 256
        policy = None
        if rng.randrange(45) == 0:
            pre = rng.randrange(depth)
            post = rng.randrange(depth - pre)
            if rng.randrange(6) == 0:
                post += depth
            policy = Policy(rng.randrange(7) > 0, rng.choice((pattern, 0)), rng.choice((0, 0xFFFF)),
                            pre, min(post, 2*depth-1), rng.randrange(20))
        word = None
        if rng.randrange(6) > 0:
            epoch_on_wire = epoch if rng.randrange(11) else (epoch - 1) % 256
            tag = pattern if rng.randrange(3) else rng.randrange(0x10000)
            word = observation(epoch_on_wire, tag, (now - rng.randrange(12)) & MASK64,
                               rng.randrange(4), rng.randrange(1, 5), rng.randrange(2))
        yield step(epoch=epoch, word=word, policy=policy, ready=rng.randrange(5) == 0,
                   active=rng.randrange(75) != 0)
    for _ in range(2*depth+8):
        yield step(epoch=epoch, ready=True)


def as_row(cycle, expected):
    policy = cycle.policy or Policy(False, 0, 0, 0, 0, 0)
    write = (cycle.reset, cycle.now, cycle.active, cycle.epoch, cycle.word is not None,
             cycle.word or 0, cycle.policy is not None, policy.enabled, policy.key, policy.mask,
             policy.pre, policy.post, policy.lifetime, cycle.ready)
    return " ".join(f"{value:x}" for value in (*write, *expected))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--address", type=int, default=2)
    parser.add_argument("--seed", type=int, default=6105)
    parser.add_argument("--cycles", type=int, default=4200)
    args = parser.parse_args()
    depth = 1 << args.address
    recorder = Recorder(depth)
    rows = []
    for cycle in generate(depth, args.seed, args.cycles):
        rows.append(as_row(cycle, recorder.observe(cycle)))
    args.output.write_text("\n".join(rows) + "\n", encoding="ascii")
    print(f"Observation recorder oracle generated {len(rows)} cycles, depth {depth}")


if __name__ == "__main__":
    main()
