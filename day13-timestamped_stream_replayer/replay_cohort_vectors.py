"""Drive independent prepared packet cohorts with an absolute-time playback oracle."""

from argparse import ArgumentParser
from collections import Counter, deque
from dataclasses import dataclass
from pathlib import Path
from random import Random


@dataclass(frozen=True)
class Beat:
    first: bool
    last: bool
    run: int
    data: int
    keep: int
    due: int


@dataclass(frozen=True)
class Plan:
    identity: int
    members: int
    runs: tuple
    release: int
    budget: int
    lanes: tuple
    ready_on: tuple


def lane_mask(lanes):
    return sum(1 << lane for lane in lanes)


def pack(fields):
    n = 0
    for value, width in fields:
        n = (n << width) | int(value)
    return n


def combine(values, width):
    return pack((value, width) for value in reversed(values))


class Playback:
    def __init__(self, lanes, depth, bytes_per_beat, tick_max):
        self.lanes, self.depth, self.full_keep = lanes, depth, (1 << bytes_per_beat)-1
        self.tick_max = tick_max
        self.reset()

    def reset(self):
        self.state, self.tick, self.launch, self.start_pulse = "idle", 0, 0, False
        self.plan = None
        self.bad, self.closed = set(), set()
        self.played, self.late = [0]*self.lanes, [0]*self.lanes
        self.stores = [deque() for _ in range(self.lanes)]
        self.status, self.deadline = 0, 0

    def evaluate(self, reset):
        active = self.plan.members if self.plan else 0
        inc = active & ~lane_mask(self.closed)
        receives = inc if self.state == "capture" and self.tick < self.deadline else 0
        outputs = [self.stores[lane][0] if (
            self.state == "play" and self.stores[lane] and self.tick >= self.launch+self.stores[lane][0].due)
                   else None for lane in range(self.lanes)]
        if reset:
            return False, 0, [None]*self.lanes, False
        return self.state == "idle", receives, outputs, self.state == "report"

    def apply(self, header, received, output, ready, done_ready):
        self.start_pulse = False
        if self.state == "idle" and header:
            self.plan = header
            self.bad, self.closed = set(), set()
            self.played, self.late = [0]*self.lanes, [0]*self.lanes
            self.stores = [deque() for _ in range(self.lanes)]
            self.status = self.launch = 0
            self.deadline = self.tick + header.budget
            if (header.members == 0 or not 0 < header.budget or self.deadline > self.tick_max or
                    any(not token for i, token in enumerate(header.runs) if header.members & (1 << i))):
                self.status = 1
                self.plan = Plan(header.identity, 0, header.runs, 0, 0, (), ())
                self.state = "report"
            else:
                self.state = "capture"
        elif self.state == "capture":
            if lane_mask(self.closed) == self.plan.members:
                self.state = "report" if self.bad else "wait"
                self.status = 3 if self.bad else 0
            elif self.tick >= self.deadline:
                self.state, self.status = "report", 2
            else:
                for lane, beat in received:
                    lane_store = self.stores[lane]
                    keep_ok = beat.keep in tuple((1 << n)-1 for n in range(1, self.full_keep.bit_length()+1))
                    framing = beat.first == (not lane_store) and (keep_ok and
                               (beat.last or beat.keep == self.full_keep))
                    time_ok = beat.due >= lane_store[-1].due if lane_store else beat.due == 0
                    stop_needed = len(lane_store)+1 == self.depth
                    if not (framing and time_ok and beat.run == self.plan.runs[lane] and
                            (beat.last or not stop_needed)):
                        self.bad.add(lane)
                    if beat.last:
                        self.closed.add(lane)
                    if lane not in self.bad:
                        lane_store.append(beat)
        elif self.state == "wait" and self.tick >= self.plan.release:
            largest = max(store[-1].due for store in self.stores if store)
            launch = self.tick + 1
            if launch + largest > self.tick_max:
                self.status, self.state = 4, "report"
            else:
                self.launch, self.start_pulse = launch, True
                self.state = "play"
        elif self.state == "play":
            if not any(self.stores):
                self.state = "report"
            else:
                for lane, beat in enumerate(output):
                    if beat and ready & (1 << lane):
                        self.stores[lane].popleft()
                        self.played[lane] += 1
                        self.late[lane] += int(self.tick > self.launch + beat.due)
        elif self.state == "report" and done_ready:
            self.state = "idle"
        self.tick = min(self.tick_max, self.tick+1)


def build(path, lanes, depth, data_w, seed, count):
    rng = Random(seed)
    run_w, time_w, delay_w = 7, 10, 4
    keep_w, count_w = data_w//8, depth.bit_length()
    max_time = (1 << time_w)-1
    full_mask = (1 << lanes)-1
    model = Playback(lanes, depth, keep_w, max_time)
    pending = None
    producers = [deque() for _ in range(lanes)]
    ready_on = (0,)*lanes
    statuses, case_hits = Counter(), Counter()
    aligned, beat_count, late_beats, held_reports = 0,0,0,0

    def frame(lane, identity, token, length, flaw):
        result=[]
        for beat_index in range(length):
            first, last = beat_index == 0, beat_index == length-1
            keep = (1 << (rng.randint(1, keep_w) if last else keep_w))-1
            due = min(beat_index*2,15)
            actual = token+1 if flaw == "run" and lane == 0 else token
            if flaw == "delay" and lane == 0 and first:
                due = 1
            if flaw == "keep" and lane == 0 and first:
                keep = 0
            data = rng.randrange(1 << data_w) ^ identity
            result.append(Beat(first, last, actual, data, keep, due))
        return result

    with path.open("w") as output_file:
        for cycle in range(count):
            clock = cycle % 1060
            reset = clock == 0
            if reset:
                model.reset()
                pending = None
                producers = [deque() for _ in range(lanes)]
            scenarios = {
                1: "aligned", 80: "header", 105: "run", 160: "incomplete",
                240: "oversize", 300: "delay", 340: "keep", 995: "overflow",
            }
            if clock in range(375, 935, 70):
                scenarios[clock] = "random"
            if clock in scenarios and pending is None:
                scenario = scenarios[clock]
                if model.state != "idle":
                    raise RuntimeError(f"case collided with prior experiment at {clock}")
                identity = cycle & 0xffff
                token = tuple(10+lane for lane in range(lanes))
                schedule = (max_time if depth==1 else max_time-1) if scenario=="overflow" else model.tick+22
                budget = 28 if scenario!="incomplete" else 6
                mask = rng.randint(1, full_mask) if scenario=="random" else full_mask
                if scenario=="header":
                    mask=0
                expected = []
                for lane in range(lanes):
                    length = depth+1 if scenario=="oversize" and lane==0 else rng.randint(1, depth)
                    if scenario=="aligned":
                        length = min(3,depth)
                    if scenario=="incomplete" and lane==lanes-1:
                        expected.append(())
                    else:
                        expected.append(frame(lane,identity,token[lane],length,scenario))
                arrivals = tuple(model.tick+2+2*lane for lane in range(lanes))
                pending = Plan(identity, mask, token, schedule, budget, tuple(expected), arrivals)
                case_hits[scenario] += 1

            previous_play = model.state == "play"
            sink_ready = full_mask if clock<1 or clock>65 else full_mask & ~(1 if 24<=clock<38 else 0)
            if clock>375 and clock<930:
                sink_ready = rng.randint(0,full_mask)
            done_ready = not (46<=clock<=60 or (clock>=375 and rng.randrange(4)==0))
            begin_ready, in_ready, out, done = model.evaluate(reset)
            offered = [producer[0] if producer and model.tick>=ready_on[i] else None
                       for i,producer in enumerate(producers)]
            packed_input = combine([
                0 if b is None else pack(((1,1),(b.first,1),(b.last,1),(b.run,run_w),
                   (b.data,data_w),(b.keep,keep_w),(b.due,delay_w))) for b in offered],
                3+run_w+data_w+keep_w+delay_w)
            packed_output = combine([
                0 if b is None else pack(((1,1),(b.first,1),(b.last,1),(b.run,run_w),
                   (b.data,data_w),(b.keep,keep_w),(b.due,delay_w))) for b in out],
                3+run_w+data_w+keep_w+delay_w)
            begin_word = 0 if pending is None else pack(((1,1),(pending.identity,16),(pending.members,lanes),
                   (combine(pending.runs,run_w),lanes*run_w),(pending.release,time_w),(pending.budget,time_w)))
            done_word = 0
            if done:
                done_word = pack(((1,1),(model.plan.identity,16),(model.status,3),
                    (lane_mask(model.bad),lanes),(model.plan.members & ~lane_mask(model.closed),lanes),
                    (combine(model.played,count_w),lanes*count_w),(combine(model.late,count_w),lanes*count_w)))
                if done_ready:
                    statuses[model.status] += 1
                else:
                    held_reports+=1
            row = (reset,sink_ready,done_ready,begin_word,packed_input,begin_ready,in_ready,
                   packed_output,model.tick,model.start_pulse,model.launch,done_word)
            output_file.write(" ".join(f"{int(field):x}" for field in row) + "\n")
            if reset:
                continue
            received=[]
            for lane, beat in enumerate(offered):
                if beat and in_ready & (1 << lane):
                    producers[lane].popleft()
                    received.append((lane,beat))
            accept = pending if begin_ready else None
            if accept:
                producers = [deque(packet) if accept.members & (1 << lane) else deque()
                             for lane, packet in enumerate(accept.lanes)]
                ready_on=accept.ready_on
                pending=None
            if model.start_pulse and all(out[i] for i in range(lanes) if model.plan.members & (1 << i)):
                aligned+=1
            if previous_play:
                for lane, beat in enumerate(out):
                    if beat and sink_ready & (1 << lane):
                        beat_count+=1
                        late_beats+=int(model.tick>model.launch+beat.due)
            model.apply(accept,received,out,sink_ready,done_ready)
    if set(statuses)!={0,1,2,3,4} or not (aligned and late_beats and held_reports):
        raise AssertionError(f"missing cohort coverage {statuses=} {aligned=} {late_beats=} {held_reports=}")
    print(f"Cohort oracle {count} cycles, verdicts={dict(statuses)}, "
          f"aligned={aligned}, beats={beat_count}, late={late_beats}, held={held_reports}, cases={dict(case_hits)}")


if __name__=="__main__":
    cli=ArgumentParser(description=__doc__)
    cli.add_argument("path",type=Path)
    cli.add_argument("--lanes",type=int,required=True)
    cli.add_argument("--depth",type=int,required=True)
    cli.add_argument("--data",type=int,required=True)
    cli.add_argument("--seed",type=int,required=True)
    cli.add_argument("--cycles",type=int,default=4240)
    args=cli.parse_args()
    build(args.path,args.lanes,args.depth,args.data,args.seed,args.cycles)
