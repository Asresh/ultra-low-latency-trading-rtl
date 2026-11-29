"""Generate a deterministic MAC gate trace with independent absolute-time accounting."""
from argparse import ArgumentParser
from collections import Counter, deque
from dataclasses import dataclass
from pathlib import Path
from random import Random

from net_wire import Packet, to_beats


@dataclass(frozen=True)
class Window:
    start: int
    stop: int
    guard: int

    def valid(self, period):
        span = self.stop - self.start
        return 0 <= self.start <= self.stop <= period and (
            self.guard == 0 if span == 0 else 0 < self.guard <= span)

    def permits(self, phase):
        return self.start <= phase and self.guard <= self.stop - phase and phase < self.stop


@dataclass(frozen=True)
class Schedule:
    period: int
    windows: tuple

    @property
    def valid(self):
        return self.period > 0 and all(window.valid(self.period) for window in self.windows)

    def field(self, name, width):
        left, right = (getattr(w, name) for w in self.windows)
        return left | (right << width)


def frame(lane, serial, payload):
    packet = Packet(0x02000000000a + lane, 0x020000000037, 0xc000020a,
                    0xc0000237 + lane, 7500 + lane, 7600 + lane, payload,
                    tags=((0x8100, 70 + lane),), ident=serial)
    return deque(to_beats(packet.serialize()))


def word(beat):
    if beat is None:
        return 0
    return (beat.first << 73) | (beat.last << 72) | (beat.keep << 64) | beat.data


def combine(counters):
    left, right = (n % (1 << 32) for n in counters)
    return left | (right << 32)


def generate(path, cycles, width, burst, seed):
    rng = Random(seed)
    open_schedule = Schedule(0, (Window(0, 0, 0),) * 2)
    initial = Schedule(28, (Window(1, 13, 9), Window(15, 28, 9)))
    invalid = Schedule(20, (Window(0, 8, 9), Window(0, 7, 3)))
    active = offered_cfg = None
    start, epoch, last_overrun, cfg_error = 0, 0, 0, 0
    served_high, owner, cutoff = 0, None, None
    sources = [frame(0, 0, b"early order"), frame(1, 1, b"capture")]
    sent, misses, waits = [0, 0], [0, 0], [0, 0]
    coverage = Counter()
    previous = [None, None]
    with path.open("w") as output:
        for edge in range(cycles):
            if edge == 0:
                offered_cfg = initial
            elif edge == 4:
                offered_cfg = invalid
            elif edge >= 56 and offered_cfg is None and rng.randrange(73) == 0:
                span = rng.randint(22, min(60, (1 << width) - 1))
                split = rng.randrange(9, span - 8)
                options = [
                    (Window(0, split, 8), Window(split, span, 8)),
                    (Window(2, span, 8), Window(0, span - 1, 8)),
                    (Window(0, 0, 0), Window(0, span, 8)),
                    (Window(0, span, 8), Window(0, span, 8)),
                    invalid.windows,
                ]
                offered_cfg = Schedule(span, rng.choice(options))
            can_config = owner is None
            configure = offered_cfg is not None and can_config
            ready = edge < 6 or 18 <= edge < 56 or edge >= 56 and rng.randrange(5) != 0
            offered = []
            for lane in range(2):
                if not sources[lane] and edge >= 56 and rng.randrange(5) != 0:
                    size = rng.randrange(1, 55)
                    sources[lane] = frame(lane, edge, bytes(rng.randrange(256) for _ in range(size)))
                beat = None
                if sources[lane] and (previous[lane] is not None or edge < 56 or rng.randrange(12)):
                    beat = sources[lane][0]
                offered.append(beat)

            phase = (edge - start) % active.period if active else 0
            valid_mask = sum(1 << i for i, b in enumerate(offered) if b is not None)
            eligible = [not active or w.permits(phase) for w in (active or open_schedule).windows]
            choices = [i for i, b in enumerate(offered) if b is not None and eligible[i]]
            chosen = owner
            if chosen is None and not configure and choices:
                chosen = choices[-1] if served_high >= burst else choices[0]
            accepted = chosen is not None and offered[chosen] is not None
            transfer = accepted and ready
            ready_mask = (1 << chosen) if transfer else 0
            cfg = offered_cfg or open_schedule
            fused_beat = sum(word(b) << (74 * lane) for lane, b in enumerate(offered))
            fields = (offered_cfg is not None, cfg.period, cfg.field("start", width),
                      cfg.field("stop", width), cfg.field("guard", width), valid_mask, fused_beat,
                      ready, can_config, cfg_error, epoch, phase, ready_mask, accepted,
                      chosen if accepted else 0, word(offered[chosen]) if accepted else 0,
                      last_overrun, combine(sent), combine(misses), combine(waits))
            output.write(" ".join(f"{int(value):x}" for value in fields) + "\n")

            cfg_error = 0
            last_overrun = 0
            if configure:
                if cfg.valid:
                    active, start = cfg, edge + 1
                    epoch = (epoch + 1) % 8
                    coverage["commits"] += 1
                else:
                    cfg_error = 1
                    coverage["invalid"] += 1
                offered_cfg = None
            elif offered_cfg is not None:
                coverage["held config"] += 1

            if owner is None and not configure:
                for lane in range(2):
                    if offered[lane] is not None and not eligible[lane]:
                        waits[lane] += 1
            if accepted and owner is None:
                owner = chosen
                cutoff = edge - phase + active.windows[chosen].stop if active else None
            if accepted and not ready:
                coverage["held output"] += 1
            if transfer:
                beat = sources[chosen].popleft()
                if beat.last:
                    sent[chosen] += 1
                    served_high = min(burst, served_high + 1) if chosen == 0 else 0
                    if cutoff is not None and edge >= cutoff:
                        last_overrun = 1 << chosen
                        misses[chosen] += 1
                    owner, cutoff = None, None
            previous = [b if not (ready_mask & (1 << i)) else None for i, b in enumerate(offered)]
    if min(sent + misses + waits) == 0 or len(coverage) < 4:
        raise RuntimeError(f"incomplete gate coverage {sent=} {misses=} {waits=} {coverage=}")
    print(f"Gate oracle {cycles} cycles, packets={sent}, overruns={misses}, blocked={waits}, {dict(coverage)}")


if __name__ == "__main__":
    cli = ArgumentParser(description=__doc__)
    cli.add_argument("output", type=Path)
    cli.add_argument("--width", type=int, required=True)
    cli.add_argument("--burst", type=int, required=True)
    cli.add_argument("--seed", type=int, required=True)
    cli.add_argument("--cycles", type=int, default=3900)
    args = cli.parse_args()
    generate(args.output, args.cycles, args.width, args.burst, args.seed)
