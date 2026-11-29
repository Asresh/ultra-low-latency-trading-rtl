"""Calculate ideal wall-edge offers for the rational replay configuration."""
from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
from fractions import Fraction
from itertools import chain
import json

from replay_format import read_tape
from replay_program import ReplayError, U16, U32, U48, U64, unsigned


@dataclass(frozen=True)
class Rate:
    integer: int
    fraction: int
    denominator: int

    def __post_init__(self):
        unsigned(self.integer, U16, "integer rate")
        unsigned(self.fraction, U16, "fractional numerator")
        unsigned(self.denominator, U16, "fractional denominator")
        if self.fraction >= self.denominator or not (self.integer or self.fraction):
            raise ReplayError("rate requires a positive step and a proper fractional remainder")

    @classmethod
    def parse(cls, text):
        try:
            ratio = Fraction(text)
        except (ValueError, ZeroDivisionError) as error:
            raise ReplayError(f"invalid rate {text!r}") from error
        whole, rest = divmod(ratio.numerator, ratio.denominator)
        return cls(whole, rest, ratio.denominator)

    @property
    def numerator(self):
        return self.integer * self.denominator + self.fraction

    def virtual_at(self, advancing_edges):
        return min(U48, advancing_edges * self.numerator // self.denominator)

    def first_edge_with_tick(self, native_tick):
        return (native_tick * self.denominator + self.numerator-1) // self.numerator


@dataclass(frozen=True)
class PlannedBeat:
    pass_id: int
    event_index: int
    tag: int
    last: bool
    native_due: int
    native_offered: int
    wall_offered: int
    wall_transferred: int
    source_tick_quantization: int
    serialized_edges: int


def plan(tape, rate, start_wall=0, repeats=1, gap=0):
    """Plan a continuously ready run; wall zero wraps modulo 64 bits."""
    unsigned(start_wall, U64, "start wall")
    unsigned(repeats, U16, "repeats")
    unsigned(gap, U32, "repeat gap")
    if not repeats or not tape.events:
        raise ReplayError("a plan requires a nonempty tape and a positive repeat count")
    next_serial_edge = 0
    pass_anchor = 0
    for pass_id in range(1, repeats+1):
        for event_index, event in enumerate(tape.events):
            due = min(U48, pass_anchor+event.tick)
            first_clock_edge = rate.first_edge_with_tick(due)
            current_edge = max(first_clock_edge, next_serial_edge)
            offered = rate.virtual_at(current_edge)
            offer_wall = (start_wall+current_edge+1) & U64
            transfer_wall = (offer_wall+1) & U64
            yield PlannedBeat(pass_id, event_index, event.tag, event.last, due, offered,
                              offer_wall, transfer_wall, rate.virtual_at(first_clock_edge)-due,
                              current_edge-first_clock_edge)
            next_serial_edge = current_edge+1
        # The terminal transfer selects the next pass and occupies one edge.
        pass_anchor = min(U48, rate.virtual_at(next_serial_edge)+gap+1)
        next_serial_edge += 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("tape")
    parser.add_argument("--rate", required=True, help="source ticks per wall edge, e.g. 2/3 or 1.25")
    parser.add_argument("--start-wall", type=lambda text: int(text, 0), default=0)
    parser.add_argument("--repeats", type=int, default=1)
    parser.add_argument("--gap", type=int, default=0)
    args = parser.parse_args()
    try:
        rate = Rate.parse(args.rate)
        tape = read_tape(args.tape)
        offers = plan(tape, rate, args.start_wall, args.repeats, args.gap)
        first = next(offers)
        print(json.dumps({"start_wall": args.start_wall, "rate_fields": asdict(rate)}))
        for beat in chain((first,), offers):
            print(json.dumps(asdict(beat)))
    except (ReplayError, OSError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
