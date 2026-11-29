"""Independent CQ coalescing oracle tracking concrete completion positions."""

from __future__ import annotations

from collections import Counter, deque
from dataclasses import dataclass, replace
from enum import IntEnum
from random import Random


WORD_MASK = 0xffffffff


def advance(cursor, count):
    return (cursor + count) & WORD_MASK


def lower_distance(newer, older):
    return (newer - older) & WORD_MASK


def lanes(values, width):
    return sum(int(value) << (index * width) for index, value in enumerate(values))


class Mode(IntEnum):
    OFF = 0
    FIXED = 1
    ADAPTIVE = 2


@dataclass(frozen=True)
class Configuration:
    bank: int
    mode: int
    low: int = 0
    high: int = 0
    delay: int = 0
    vector: int = 0

    def valid(self, banks, depth):
        if self.bank >= banks:
            return False
        if self.mode == Mode.OFF:
            return self.low == self.high == self.delay == 0
        if self.mode == Mode.FIXED:
            return 0 < self.low == self.high <= depth
        return self.mode == Mode.ADAPTIVE and 0 < self.low <= self.high <= depth


@dataclass(frozen=True)
class View:
    enabled: bool = False
    head: int = 0
    tail: int = 0
    epoch_step: bool = False
    configuring: bool = False


@dataclass(frozen=True)
class Input:
    reset: bool
    views: tuple[View, ...]
    config: Configuration | None
    ready: bool

    def words(self):
        cfg = self.config or Configuration(0,0)
        return (
            self.reset,lanes((view.enabled for view in self.views),1),
            lanes((view.head for view in self.views),32),lanes((view.tail for view in self.views),32),
            lanes((view.epoch_step for view in self.views),1),
            lanes((view.configuring for view in self.views),1),
            self.config is not None,cfg.bank,cfg.mode,cfg.low,cfg.high,cfg.delay,cfg.vector,self.ready,
        )


@dataclass(frozen=True)
class Report:
    bank: int
    epoch: int
    vector: int
    reason: int
    head: int
    start: int
    tail: int
    new: int
    outstanding: int
    age: int
    threshold: int

    def words(self):
        return (self.bank,self.epoch,self.vector,self.reason,self.head,self.start,self.tail,
                self.new,self.outstanding,self.age,self.threshold)


@dataclass(frozen=True)
class Output:
    cfg_ready: bool
    cfg_error: bool
    report: Report | None
    epochs: tuple
    exhausted: tuple
    faulted: tuple
    epoch_width: int

    def words(self):
        return (
            self.cfg_ready,self.cfg_error,self.report is not None,
            *(self.report.words() if self.report else [0]*11),
            lanes(self.epochs,self.epoch_width),lanes(self.exhausted,1),lanes(self.faulted,1),
        )


@dataclass(frozen=True)
class Completion:
    cursor: int
    age: int = 0
    claimed: bool = False


class Queue:
    def __init__(self, index):
        self.index = index
        self.epoch = 0
        self.exhausted = self.faulted = self.active = False
        self.policy = Configuration(index,Mode.OFF)
        self.target = 0
        self.head = self.tail = 0
        self.records = []

    def project(self, view, depth):
        if not self.active or not view.enabled or view.epoch_step or view.configuring or self.exhausted:
            return None,0,False
        retired = lower_distance(view.tail,self.tail)
        released = lower_distance(view.head,self.head)
        valid = retired <= 1 and released <= len(self.records) and lower_distance(view.tail,view.head) <= depth
        if not valid or self.faulted:
            return None,0,not valid
        window = self.records[released:]
        if retired:
            window = [*window,Completion(self.tail)]
        return window,released,False

    def propose(self, view, window, depth):
        if self.policy.mode == Mode.OFF or window is None:
            return None
        unsignaled = [record for record in window if not record.claimed]
        if not unsignaled:
            return None
        oldest = unsignaled[0]
        reasons = (len(unsignaled) >= self.target,
                   self.policy.delay != 0 and oldest.age >= self.policy.delay,
                   len(window) == depth)
        reason = lanes(reasons,1)
        if not reason:
            return None
        return Report(self.index,self.epoch,self.policy.vector,reason,view.head,oldest.cursor,
                      view.tail,len(unsignaled),len(window),oldest.age,self.target)

    def update(self, view, projected, config, delivered, age_max, epoch_max):
        window, released, invalid = projected
        if view.epoch_step:
            self.active = view.enabled
            self.exhausted |= self.epoch == epoch_max
            self.epoch = min(epoch_max,self.epoch+1)
            self.faulted = view.head != view.tail
            self.head,self.tail = view.head,view.tail
            self.records.clear()
        elif window is not None:
            self.records = [
                replace(record,
                        age=0 if record.cursor == self.tail else min(age_max,record.age+1),
                        claimed=record.claimed or delivered)
                for record in window
            ]
            self.head,self.tail = view.head,view.tail
        elif invalid:
            self.faulted = True
        if config is not None:
            self.policy,self.target = config,config.low
        elif view.epoch_step:
            self.target = self.policy.low
        elif window is not None and released and self.policy.mode == Mode.ADAPTIVE:
            self.target = max(self.policy.low,min(self.policy.high,released))


class Broker:
    def __init__(self, banks, depth, age_width, epoch_width):
        self.banks,self.depth = banks,depth
        self.age_max = (1 << age_width) - 1
        self.epoch_width = epoch_width
        self.epoch_max = (1 << epoch_width) - 1
        self.reset()

    def reset(self):
        self.queues = [Queue(index) for index in range(self.banks)]
        self.order = deque(range(self.banks))
        self.report = None
        self.cfg_error = False

    def step(self, offered):
        queues = self.queues
        visible = Output(
            not offered.reset,self.cfg_error,self.report if not offered.reset else None,
            tuple(queue.epoch for queue in queues),tuple(queue.exhausted for queue in queues),
            tuple(queue.faulted for queue in queues),self.epoch_width,
        )
        if offered.reset:
            self.reset()
            return visible
        valid_cfg = offered.config and offered.config.valid(self.banks,self.depth)
        selected = None
        projections = [queue.project(view,self.depth) for queue,view in zip(queues,offered.views)]
        if visible.report is None or offered.ready:
            self.report = None
            for index in self.order:
                if valid_cfg and offered.config.bank == index:
                    continue
                candidate = queues[index].propose(offered.views[index],projections[index][0],self.depth)
                if candidate:
                    self.report,selected = candidate,index
                    break
        if selected is not None:
            while self.order[0] != selected:
                self.order.rotate(-1)
            self.order.rotate(-1)
        for index,(queue,view,projection) in enumerate(zip(queues,offered.views,projections)):
            cfg = offered.config if valid_cfg and offered.config.bank == index else None
            queue.update(view,projection,cfg,selected == index,self.age_max,self.epoch_max)
        self.cfg_error = offered.config is not None and not valid_cfg
        return visible


class Traffic:
    def __init__(self, banks, depth, age, key_width, seed):
        self.banks,self.depth,self.key_width = banks,depth,key_width
        self.age_max = (1 << age)-1
        self.rng = Random(seed)
        self.metrics = Counter()
        self.views = [View() for _ in range(banks)]

    def policy(self, bank, mode, valid=True):
        rng = self.rng
        minimum = rng.randint(1,self.depth)
        delay = rng.randrange(self.age_max+1)
        if not valid:
            return Configuration(bank,3,minimum,self.depth,delay,0)
        if mode == Mode.OFF:
            return Configuration(bank,mode)
        high = minimum if mode == Mode.FIXED else rng.randint(minimum,self.depth)
        return Configuration(bank,mode,minimum,high,delay,rng.randrange(65536))

    def offer(self, edge):
        _, position = divmod(edge, 883)
        rng = self.rng
        if position == 0:
            self.views = [View() for _ in range(self.banks)]
            return Input(True,tuple(self.views),None,False)
        if 1 <= position <= self.banks:
            index = position-1
            base = advance(WORD_MASK-1,rng.randrange(4))
            self.views[index] = View(True,base,base,True)
            self.metrics["epoch_steps"] += 1
            cfg = Configuration(index,Mode.ADAPTIVE,1,self.depth,min(self.age_max,5),0x1400+index)
        else:
            cfg = None
            if rng.randrange(43) == 0:
                key = rng.randrange(1 << self.key_width)
                cfg = self.policy(key, rng.randrange(3),rng.randrange(5)!=0)
        views = []
        for index,old in enumerate(self.views):
            if 1 <= position <= self.banks and index == position-1:
                views.append(old)
                continue
            if 790 <= position < 850 and index == 0:
                new = advance(old.tail,rng.randrange(10))
                views.append(View(bool(position&1),new,new,True))
                self.metrics["epoch_steps"] += 1
                continue
            if position % 143 == 34 and position > 200 and index == self.banks-1:
                new = advance(old.tail,rng.randrange(10))
                views.append(View(True,new,new,True))
                self.metrics["epoch_steps"] += 1
                continue
            if not old.enabled or position <= self.banks:
                views.append(replace(old,epoch_step=False))
                continue
            count = lower_distance(old.tail,old.head)
            paused = 350 <= position < 355
            corrupt = position in (207,633) and index == self.banks-1
            r = rng.randint(1,count) if count and rng.randrange(10) == 0 and not paused else 0
            t = rng.randrange(4) == 0 and count < self.depth and not paused
            head,tail = advance(old.head,r),advance(old.tail,2 if corrupt else int(t))
            self.metrics["release_rows"] += r
            self.metrics["native_retires"] += t
            self.metrics["tail_wraps"] += tail < old.tail
            views.append(View(True,head,tail,False,paused))
        self.views = views
        ready = rng.randrange(4) != 0 and position % 103 < 70
        return Input(False,tuple(views),cfg,ready)

    def observe(self, offered, pins):
        report = pins.report
        self.metrics["faulted_cycles"] += any(pins.faulted)
        self.metrics["exhausted_cycles"] += any(pins.exhausted)
        self.metrics["cfg_errors"] += pins.cfg_error
        if report:
            if offered.ready:
                self.metrics["transfers"] += 1
                for index, name in enumerate(("batch","timer","full")):
                    self.metrics[name] += bool(report.reason & (1 << index))
                self.metrics["stale_deliveries"] += report.epoch != pins.epochs[report.bank]
            else:
                self.metrics["held_cycles"] += 1
