"""Check recorded native receipt bounds and convert endpoints through PPS epochs."""
import argparse
from dataclasses import dataclass
import json
from pathlib import Path

from latency_capture import event_json, read_event
from latency_reference import Status, modular_delta
from latency_units import RateMap


STATUS = ("on_time", "late", "unresolved", "missing", "bad_time", "fenced")
U64 = (1 << 64)-1
HALF = 1 << 63


def signed65(number):
    if not 0 <= number < 1 << 65:
        raise ValueError("receipt bound exceeds 65 bits")
    return number-(1 << 65) if number >= 1 << 64 else number


@dataclass(frozen=True)
class Bracket:
    epoch: int
    disposition: int
    found: int
    report_tick: int
    deadline: int
    start_receipt: int
    stop_receipt: int
    low: int
    high: int
    event_word: int

    @classmethod
    def parse(cls,line):
        fields=line.split()
        if len(fields)!=10:
            raise ValueError("receipt row needs ten fields")
        epoch,disposition,found=map(int,fields[:3])
        tick,deadline,a,b,lo,hi,word=(int(field,16) for field in fields[3:])
        if (not 0 <= epoch < 256 or not 0 <= disposition < len(STATUS) or not 0 <= found < 4
                or any(not 0 <= value <= U64 for value in (tick,deadline,a,b))
                or not 0 <= word < 1 << 320):
            raise ValueError("receipt field exceeds its pin width")
        return cls(epoch,disposition,found,tick,deadline,a,b,signed65(lo),signed65(hi),word)

    def render(self, clock=None):
        event=read_event(self.event_word)
        if event.status != Status.MATCH:
            raise ValueError("receipt report does not contain a native MATCH")
        if (not self.found&1 and self.start_receipt) or (not self.found&2 and self.stop_receipt):
            raise ValueError("unqualified receipt field is nonzero")
        start_age=modular_delta(self.report_tick,event.start_tick)
        stop_age=modular_delta(self.report_tick,event.end_tick)
        data=event_json(event)
        data.update(epoch=self.epoch, disposition=STATUS[self.disposition], evidence=self.found,
                    report_received=self.report_tick, deadline_ticks=self.deadline,
                    start_receipt=self.start_receipt if self.found&1 else None,
                    stop_receipt=self.stop_receipt if self.found&2 else None,
                    lower_ticks=None,upper_ticks=None,lower_q32=None,upper_q32=None)
        if self.disposition >= 3:
            if self.low or self.high or self.found==3 or (self.disposition!=3 and self.found):
                raise ValueError("unusable bracket claimed valid interval fields")
            return data
        first=modular_delta(self.report_tick,self.start_receipt)
        second=modular_delta(self.report_tick,self.stop_receipt)
        if (self.found!=3 or not 0 <= first <= start_age < HALF or not 0 <= second <= stop_age < HALF
                or self.low!=first-stop_age or self.high!=start_age-second or self.low>self.high):
            raise ValueError("bounds contradict endpoint receipt evidence")
        determined = 0 if self.high <= self.deadline else 1 if self.low > self.deadline else 2
        if determined != self.disposition:
            raise ValueError("deadline disposition contradicts recorded bounds")
        data.update(lower_ticks=self.low,upper_ticks=self.high)
        if clock is not None:
            data.update(
                lower_q32=clock.integrated(event.end_tick)-clock.integrated(self.start_receipt),
                upper_q32=clock.integrated(self.stop_receipt)-clock.integrated(event.start_tick),
            )
        return data


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture",type=Path)
    parser.add_argument("--epochs",type=Path)
    parser.add_argument("--native-fixture",action="store_true")
    args=parser.parse_args()
    clock=RateMap.parse(json.loads(args.epochs.read_text())) if args.epochs else None
    with args.capture.open(encoding="ascii") as source:
        rows=[Bracket.parse(line).render(clock) for line in source if line.strip()]
    if args.native_fixture:
        expected=("on_time","late","unresolved","missing","on_time","on_time")
        actual=tuple(row["disposition"] for row in rows)
        if actual!=expected or tuple(row["epoch"] for row in rows)!=(0,0,0,0,0,1):
            raise ValueError("native fixture results changed")
    for row in rows:
        print(json.dumps(row))


if __name__=="__main__":
    main()
