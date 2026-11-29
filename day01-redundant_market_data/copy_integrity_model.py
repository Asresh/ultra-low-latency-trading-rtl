"""Independent exact-byte and output-queue model for Day 01 copy evidence."""

from collections import deque
from dataclasses import dataclass, field
from itertools import zip_longest
from random import Random

MASK64 = (1 << 64) - 1
MAX32 = (1 << 32) - 1
A, B, REPAIR, UNKNOWN = range(4)
STORE, RESIDENT, LATE = 1, 2, 3


def packed(fields):
    word = 0
    for value, width in fields:
        assert 0 <= value < 1 << width
        word = word * (1 << width) + value
    return word


@dataclass(frozen=True)
class Geometry:
    size: int = 16
    window: int = 4
    retired: int = 3
    epoch_width: int = 3
    tick_width: int = 9
    depth: int = 3

    @property
    def offset_width(self):
        return self.size.bit_length()

    @property
    def tick_mask(self):
        return (1 << self.tick_width) - 1

    def parameters(self):
        return {
            "MESSAGE_BYTES": self.size, "WINDOW": self.window, "RETIRED": self.retired,
            "EPOCH_W": self.epoch_width, "TICK_W": self.tick_width, "EVIDENCE_DEPTH": self.depth,
        }


@dataclass(frozen=True)
class Candidate:
    source: int
    sequence: int
    data: bytes
    disposition: int
    extra: bytes = b""

    @property
    def word(self):
        return int.from_bytes(self.data + self.extra, "little")


@dataclass(frozen=True)
class Copy:
    source: int
    data: bytes
    time: int


@dataclass
class Copies:
    first: Copy
    first_live: Copy = None
    sources: set = field(default_factory=set)


@dataclass(frozen=True)
class Difference:
    differs: bool = False
    offset: int = 0
    previous: int = 0
    latest: int = 0

    @classmethod
    def compare(cls, old, new):
        for offset, (a, b) in enumerate(zip_longest(old, new)):
            if a != b:
                return cls(True, offset, 0 if a is None else a, 0 if b is None else b)
        return cls()


@dataclass(frozen=True)
class Comparison:
    canonical: Copy = None
    canonical_delta: int = 0
    canonical_diff: Difference = Difference()
    live: Copy = None
    live_delta: int = 0
    live_diff: Difference = Difference()
    repeated: bool = False

    def encode(self, geometry, epoch, candidate):
        first, cd, live, ld = self.canonical, self.canonical_diff, self.live, self.live_diff
        return packed((
            (epoch,geometry.epoch_width), (candidate.sequence,64), (candidate.source,2),
            (first.source if first else UNKNOWN,2), (live.source if live else UNKNOWN,2),
            (candidate.disposition == LATE,1), (first is not None,1),
            (self.repeated,1), (cd.differs,1), (live is not None,1), (ld.differs,1),
            (len(first.data) if first else 0,16), (len(candidate.data),16),
            (len(live.data) if live else 0,16), (self.canonical_delta,geometry.tick_width),
            (self.live_delta,geometry.tick_width), (cd.offset,geometry.offset_width),
            (ld.offset,geometry.offset_width), (cd.previous,8), (cd.latest,8),
            (ld.previous,8), (ld.latest,8),
        ))


class Integrity:
    """Use a dictionary of immutable byte strings and a deque of evidence offers."""

    def __init__(self, geometry):
        self.geometry = geometry
        self.reset()

    def reset(self):
        self.time = 0
        self.reports = deque()
        self.dropped = 0
        self.clear()

    def clear(self):
        self.copies = {}
        self.stats = [0]*15
        self.interfeed_conflict = False

    def stat(self, index):
        if index == 11:
            return self.dropped
        if index == 15:
            return len(self.reports)
        return self.stats[index]

    def bump(self, index):
        self.stats[index] = min(MAX32, self.stats[index] + 1)

    def compare(self, expected, candidate, copy):
        old = self.copies.get(candidate.sequence)
        behind = (expected-candidate.sequence) & MASK64
        too_late = candidate.disposition == LATE and not 0 < behind <= self.geometry.retired
        if not old or too_late:
            self.bump(3)
            return Comparison()
        self.bump(2 if candidate.disposition == LATE else 1)
        repeated = copy.source in old.sources
        if repeated:
            self.bump(9)
        old.sources.add(copy.source)
        first = old.first
        dfirst = Difference.compare(first.data, copy.data)
        self.bump(5 if dfirst.differs else 4)
        since_first = (copy.time-first.time) & self.geometry.tick_mask
        if not repeated:
            self.stats[13] = max(self.stats[13], min(since_first, MAX32))
        anchor = old.first_live
        if copy.source == REPAIR or (anchor and anchor.source == copy.source):
            anchor = None
        if copy.source != REPAIR and old.first_live is None:
            old.first_live = copy
        dpeer = Difference()
        since_peer = 0
        if anchor:
            dpeer = Difference.compare(anchor.data,copy.data)
            since_peer = (copy.time-anchor.time) & self.geometry.tick_mask
            self.bump(7 if dpeer.differs else 6)
            self.interfeed_conflict |= dpeer.differs
            if not repeated:
                self.stats[12] = max(self.stats[12], min(since_peer, MAX32))
        return Comparison(first,since_first,dfirst,anchor,since_peer,dpeer,repeated)

    def step(self, *, epoch, expected, clear=False, candidate=None, ready=False):
        if ready and self.reports:
            self.reports.popleft()
        if clear:
            self.clear()
        elif candidate and candidate.source != UNKNOWN:
            source = candidate.source
            if source == REPAIR:
                self.bump(8)
            copy = Copy(source,candidate.data,self.time)
            if candidate.disposition == STORE:
                self.bump(0)
                self.copies[candidate.sequence] = Copies(copy,copy if source != REPAIR else None,{source})
            else:
                self.bump(14)
                report = self.compare(expected,candidate,copy).encode(self.geometry,epoch,candidate)
                if len(self.reports) < self.geometry.depth:
                    self.reports.append(report)
                else:
                    self.bump(10)
                    self.dropped = min(MAX32,self.dropped+1)
        self.time = (self.time+1) & self.geometry.tick_mask


class Vectors:
    def __init__(self, geometry, seed):
        self.shape = geometry
        self.model = Integrity(geometry)
        self.rng = Random(seed)
        self.lines = []
        self.epoch = 1
        self.expected = MASK64-1
        self.resident = {}

    def cycle(self, candidate=None, *, clear=False, ready=None, stat=None):
        if ready is None:
            ready = self.rng.randrange(5) != 0
        if stat is None:
            stat = self.rng.randrange(16)
        monitor = self.model
        status = int(bool(monitor.reports))
        head = monitor.reports[0] if status else 0
        c = candidate
        values = (
            self.epoch,self.expected,clear,c.disposition if c else 0,
            c.source if c else 0,c.sequence if c else 0,len(c.data) if c else 0,c.word if c else 0,
            int(ready),stat,status,head,monitor.stat(stat),int(monitor.interfeed_conflict),
        )
        self.lines.append(" ".join(f"{int(value):x}" for value in values))
        monitor.step(epoch=self.epoch,expected=self.expected,clear=clear,candidate=c,ready=ready)
        if clear:
            self.resident.clear()
        if candidate and candidate.disposition == STORE and candidate.source != UNKNOWN:
            self.resident[candidate.sequence] = candidate.data

    def move(self):
        if self.expected in self.resident:
            self.resident.pop(self.expected)
            self.expected = (self.expected+1) & MASK64

    def directed(self):
        start = self.expected
        self.cycle(Candidate(REPAIR,start,b"abcd",STORE,b"extra"),ready=False)
        self.cycle(Candidate(A,start,b"abcd",RESIDENT),ready=False)
        self.move()
        self.cycle(Candidate(B,start,b"abC",LATE),ready=False)
        self.cycle(Candidate(B,start,b"abcd",LATE),ready=False)
        for _ in range(9):
            self.cycle(Candidate(A,start,b"abcd",LATE),ready=False)
        self.epoch = 2
        self.expected = start
        self.cycle(clear=True,ready=False)
        self.cycle(Candidate(A,start,b"",STORE,b"poison"))
        self.cycle(Candidate(B,start,b"",RESIDENT,b"different"))
        self.cycle(Candidate(B,start,b"\x00",RESIDENT),ready=False)
        self.move()
        for _ in range(self.shape.retired):
            self.cycle(Candidate(A,self.expected,b"\x99",STORE))
            self.move()
        self.cycle(Candidate(REPAIR,start,b"don't compare",LATE),ready=False)
        for _ in range((1 << self.shape.tick_width) + 1):
            self.cycle()
        self.cycle(Candidate(B,(self.expected-1)&MASK64,b"\x99",LATE))

    def randomize(self, edges):
        rng = self.rng
        shape = self.shape
        for i in range(edges):
            if i % 211 == 0:
                self.epoch = (self.epoch+1) % (1 << shape.epoch_width)
                self.expected = MASK64-rng.randrange(16)
                self.cycle(clear=True)
            if rng.getrandbits(1):
                self.move()
            relative = rng.randrange(-shape.retired-3,shape.window)
            sequence = (self.expected+relative) & MASK64
            previous = self.model.copies.get(sequence)
            body = (previous.first.data if previous and rng.randrange(3)==0 else
                    bytes(rng.randrange(256) for _ in range(rng.randrange(shape.size+1))))
            source = rng.choice((A,B,REPAIR))
            mode = LATE if relative<0 else RESIDENT if sequence in self.resident else STORE
            padding = bytes(rng.randrange(256) for _ in range(shape.size-len(body)))
            self.cycle(Candidate(source,sequence,body,mode,padding),ready=rng.randrange(5)==0)
        for stat in range(16):
            self.cycle(stat=stat,ready=True)
