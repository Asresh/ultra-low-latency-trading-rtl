"""Integer oracle for the native rate-aware replay and its ready/valid pins."""
from __future__ import annotations

import argparse
from dataclasses import dataclass
from fractions import Fraction
from pathlib import Path
import random


APPEND, CLEAR, START, PAUSE, RESUME, STOP = range(6)
OK, BAD_OP, BUSY, FULL, BAD_TIME, BAD_KEEP, BAD_TAG, EMPTY, OPEN, BAD_REPEAT, BAD_STATE, BAD_RATE, BAD_CLOCK = (
    range(13)
)
MAX_WALL = (1 << 64) - 1
MAX_TICK = (1 << 48) - 1
MAX_COUNT = (1 << 32) - 1


@dataclass(frozen=True)
class Request:
    op: int
    tick: int = 0
    data: int = 0
    keep: int = 0
    last: bool = False
    tag: int = 0
    repeats: int = 1
    gap: int = 0
    rate: tuple[int, int, int] = (1, 0, 1)


@dataclass(frozen=True)
class Beat:
    offset: int
    data: int
    keep: int
    last: bool
    tag: int

    @classmethod
    def from_request(cls, request):
        width = request.keep.bit_length() * 8
        return cls(request.tick, request.data % (1 << width), request.keep, request.last, request.tag)


@dataclass(frozen=True)
class Offer:
    beat: Beat
    due: int
    tick: int
    pass_id: int
    wall: int


class Replay:
    def __init__(self, depth):
        self.depth = depth
        self.reset()

    def reset(self):
        self.tape = []
        self.response = None
        self.held = None
        self.active = self.paused = self.done = self.draining = False
        self.fault = False
        self.expected = self.observed = self.start_wall = self.previous_wall = 0
        self.speed = Fraction(1, 1)
        self.raw_denominator = 1
        self.active_edges = 0
        self.base = self.next_event = self.pass_id = self.pass_limit = self.gap = 0
        self.stats = [0] * 4

    @property
    def tick(self):
        return min(MAX_TICK, int(self.speed * self.active_edges))

    @property
    def phase(self):
        position = self.speed * self.active_edges
        return int((position % 1) * self.raw_denominator)

    def status(self, request, broken):
        if request.op == APPEND:
            if self.active:
                return BUSY
            if len(self.tape) >= self.depth:
                return FULL
            if self.tape and self.tape[-1].offset > request.tick:
                return BAD_TIME
            if (request.keep == 0 or request.keep & (request.keep + 1)
                    or (not request.last and request.keep != 0xFF)):
                return BAD_KEEP
            if self.tape and not self.tape[-1].last and self.tape[-1].tag != request.tag:
                return BAD_TAG
            return OK
        if request.op == CLEAR:
            return BUSY if self.active else OK
        if request.op == START:
            integer, rem, divisor = request.rate
            if self.active:
                return BUSY
            if not self.tape:
                return EMPTY
            if not self.tape[-1].last:
                return OPEN
            if not request.repeats:
                return BAD_REPEAT
            if rem >= divisor or not (integer or rem):
                return BAD_RATE
            return OK
        if request.op in (PAUSE, RESUME, STOP):
            if (not self.active or self.draining or request.op == PAUSE and self.paused
                    or request.op == RESUME and not self.paused):
                return BAD_STATE
            return BAD_CLOCK if request.op != STOP and broken else OK
        return BAD_OP

    def output(self, response_ready):
        response = self.response or (0, 0)
        offer = self.held
        payload = (offer.beat.data, offer.beat.keep, offer.beat.last, offer.beat.tag, offer.due,
                   offer.tick, offer.pass_id, offer.wall) if offer else (0,) * 8
        return (self.response is None or response_ready, self.response is not None, *response,
                bool(offer), *payload, self.active, self.paused, self.done, self.tick, self.phase,
                self.start_wall, self.fault, self.expected, self.observed, *self.stats)

    def step(self, wall, request=None, response_ready=True, ready=False, reset=False):
        if reset:
            self.reset()
            return (0,) * 26
        result = self.output(response_ready)
        following = (self.previous_wall + 1) & MAX_WALL
        monitoring = self.active and not self.draining and not self.fault
        broken = monitoring and wall != following
        if monitoring:
            if broken:
                self.fault = True
                self.expected, self.observed = following, wall
            else:
                self.previous_wall = wall

        operation = None
        if result[0]:
            if request is None:
                self.response = None
            else:
                status = self.status(request, broken)
                if status == OK:
                    operation = request.op
                    if operation == APPEND:
                        self.tape.append(Beat.from_request(request))
                    elif operation == CLEAR:
                        self.tape.clear()
                self.response = status, len(self.tape)

        self.done = False
        if operation == START:
            self.begin(wall, request)
        elif self.active:
            self.play(operation, ready, broken, wall)
        return result

    def begin(self, wall, request):
        whole, rem, denom = request.rate
        self.speed = Fraction(whole * denom + rem, denom)
        self.raw_denominator = denom
        self.start_wall = self.previous_wall = wall
        self.expected = self.observed = 0
        self.fault = False
        self.active_edges = self.base = self.next_event = 0
        self.pass_id = 1
        self.pass_limit, self.gap = request.repeats, request.gap
        self.active = True
        self.paused = self.draining = False
        self.stats = [0] * 4

    def play(self, op, ready, broken, wall):
        prior_tick = self.tick
        native_step = not (self.paused or self.draining or broken or op in (PAUSE, STOP))
        self.active_edges += native_step
        if op == PAUSE:
            self.paused = True
        elif op == RESUME:
            self.paused = False
        end_pass = False
        if self.held and ready:
            end_pass = self.next_event == len(self.tape)
            changes = (1, self.held.beat.last, self.held.tick > self.held.due, end_pass)
            self.stats = [min(a+b, MAX_COUNT) for a, b in zip(self.stats, changes)]
            self.held = None

        if self.draining or broken or op == STOP:
            if self.held:
                self.draining = True
            else:
                self.finish()
        elif end_pass:
            if self.pass_id == self.pass_limit:
                self.finish()
            else:
                self.pass_id += 1
                self.base = min(prior_tick + self.gap + 1, MAX_TICK)
                self.next_event = 0
        elif native_step and not self.held and self.next_event < len(self.tape):
            beat = self.tape[self.next_event]
            due = min(self.base + beat.offset, MAX_TICK)
            if due <= prior_tick:
                self.held = Offer(beat, due, prior_tick, self.pass_id, wall)
                self.next_event += 1

    def finish(self):
        self.active = self.paused = self.draining = False
        self.done = True


def generate(depth, seed, runs):
    rng = random.Random(seed)
    replay = Replay(depth)
    wall = 100

    def step(req=None, *, ready=False, rsp=True, reset=False, advance=1):
        nonlocal wall
        wall = (wall + advance) & MAX_WALL
        expected = replay.step(wall, req, rsp, ready, reset)
        cmd = req or Request(0)
        inputs = (reset, wall, req is not None, cmd.op, cmd.tick, cmd.data, cmd.keep, cmd.last,
                  cmd.tag, cmd.repeats, cmd.gap, *cmd.rate, rsp, ready)
        return " ".join(f"{field:x}" for field in (*inputs, *expected))

    yield step(reset=True)
    yield step(Request(START, rate=(0, 0, 0)))
    for index in range(min(4, depth)):
        yield step(Request(APPEND, 3*index, 0xDFCB00BA67+index, 0x1F, True, 0x71+index))
    yield step(Request(START, rate=(1, 2, 2)))
    yield step(Request(START, rate=(0, 0, 1)))
    yield step(Request(START, repeats=0, rate=(1, 0, 0)))
    yield step(Request(START, rate=(1, 0, 0)))
    wall = MAX_WALL-6
    yield step(Request(START, repeats=2, gap=4, rate=(0, 2, 3)))
    yield step()
    yield step(Request(PAUSE), rsp=False)
    yield step(Request(PAUSE), rsp=True)
    for _ in range(6):
        yield step(rsp=False)
    yield step(Request(RESUME))
    for i in range(92):
        yield step(ready=i > 8 and (i % 7 != 1))
    if replay.active:
        raise AssertionError("deterministic repeated run did not finish")
    yield step(Request(START, gap=2, rate=(3, 2, 3)))
    yield step()
    yield step()
    yield step(Request(PAUSE), advance=4)
    for _ in range(4):
        yield step(advance=0)
    yield step(ready=True, advance=-1)
    yield step(advance=0)
    yield step(Request(START, repeats=2, rate=(1, 0, 2)))
    yield step(ready=True)
    yield step(Request(PAUSE), ready=True)
    yield step(Request(RESUME), advance=0)
    yield step(ready=True)
    wall = MAX_WALL-2
    yield step(Request(START, rate=(2, 1, 3)))
    while replay.active:
        yield step(ready=True)
    yield step(Request(CLEAR))

    rates = [(0, 1, 9), (0, 8, 9), (1, 0, 1), (0, 2, 3), (1, 1, 2),
             (5, 4, 7), (65535, 65534, 65535), (0, 2, 4)]
    for run in range(runs):
        yield step(Request(CLEAR), advance=rng.randrange(-5, 20))
        count = rng.randint(1, depth)
        tick, tag = 0, rng.randrange(65536)
        last = True
        for index in range(count):
            tick += rng.randrange(1 if run % 8 == 0 else 6)
            if last:
                tag = (tag+1) & 0xFFFF
            last = index == count-1 or rng.randrange(3) == 1
            keep = (1 << rng.randint(1, 8))-1 if last else 0xFF
            yield step(Request(APPEND, tick, rng.getrandbits(64), keep, last, tag))
        rate = rates[run % len(rates)]
        yield step(Request(START, repeats=rng.randrange(1, 4), gap=rng.randrange(7), rate=rate))
        for cycle in range(1600):
            if not replay.active:
                break
            op = None
            if rng.randrange(29) == 0:
                op = Request(rng.choice((PAUSE, RESUME, STOP, APPEND, START, CLEAR)),
                             rate=rng.choice(rates))
            elif replay.paused and rng.randrange(3) == 0:
                op = Request(RESUME)
            delta = 1
            if cycle in (18, 26, 75) and run % 4 != 0:
                delta = rng.choice((0, 3, -2))
            yield step(op, ready=rng.randrange(5) > 1, rsp=rng.randrange(6) != 0, advance=delta)
        if replay.active:
            yield step(Request(STOP), ready=True)
            yield step(ready=True)
        if run % 9 == 0:
            yield step(reset=True)
    yield step(ready=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--depth", type=int, default=4)
    parser.add_argument("--seed", type=int, default=13045)
    parser.add_argument("--runs", type=int, default=90)
    args = parser.parse_args()
    rows = list(generate(args.depth, args.seed, args.runs))
    args.output.write_text("\n".join(rows) + "\n", encoding="ascii")
    print(f"Rational replay oracle generated {len(rows)} edges with tape depth {args.depth}")


if __name__ == "__main__":
    main()
