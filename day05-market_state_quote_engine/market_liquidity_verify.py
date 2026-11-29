"""Differential native MBO and displayed replenishment campaigns."""

from argparse import ArgumentParser
from collections import Counter
from dataclasses import dataclass, replace
from pathlib import Path
from random import Random

from market_reference import Command, Config, CycleInput, Engine, MUTATIONS, Operation as Op, Status
from queue_position_model import bits, lanes

OUT_OF_RANGE, WRONG_RUN, FENCED, WRONG_EPOCH, WRONG_GENERATION = range(1, 6)
NONE, OPEN, FILLED, EXPIRED, OVERFLOW = range(5)


@dataclass(frozen=True)
class Geometry:
    market: Config
    generations: int
    totals: int
    horizon: int
    run: int = 8

    @property
    def widths(self):
        market = self.market
        return market.banks.bit_length(), market.levels.bit_length(), market.slots.bit_length()

    @property
    def depth(self):
        return self.market.quantity_width + self.widths[2]

    @property
    def leg(self):
        return 2 + self.widths[1] + 2*self.depth + 2*self.widths[2] + 2*self.market.quantity_width

    @property
    def age(self):
        return self.horizon.bit_length()

    @property
    def record(self):
        return 3 + 2*self.market.sequence_width + self.age + 2*self.depth + 6*self.totals

    def params(self):
        return (self.market.rtl_parameters() | {
            "GEN_W": self.generations, "VOLUME_W": self.totals,
            "WINDOW_TICKS": self.horizon, "RUN_W": self.run,
        })


BASE = Config(banks=2, levels=5, slots=5, quantity_width=6, sequence_width=5,
              epoch_width=3, tag_width=9, idle_ticks=5)
PROFILES = {
    "main": Geometry(BASE, 4, 6, 3),
    "solo": Geometry(replace(BASE, banks=1, slots=1, levels=1,
                             quantity_width=4, epoch_width=2, idle_ticks=2), 3, 4, 1),
    "wide": Geometry(replace(BASE, banks=3, slots=7, levels=7,
                             quantity_width=8, sequence_width=6, epoch_width=2), 4, 12, 5),
}


@dataclass(frozen=True)
class Leg:
    key: tuple
    before: tuple
    after: tuple
    removed: int
    added: int

    def wire(self, g):
        _, price_w, id_w = g.widths
        side, price = self.key
        return bits((1, 1), (side, 1), (price, price_w),
                    (self.before[0], g.depth), (self.after[0], g.depth),
                    (self.before[1], id_w), (self.after[1], id_w),
                    (self.removed, g.market.quantity_width), (self.added, g.market.quantity_width))


def native_legs(cmd, before, after):
    """Derive the native word from the independent order dictionaries."""
    if cmd.op not in MUTATIONS:
        return []

    def level(orders, key):
        leaves = [entry.size for entry in orders.values() if (entry.side, entry.price) == key]
        return sum(leaves), len(leaves)

    old = before.get(cmd.order_id)
    new = after.get(cmd.new_id if cmd.op == Op.REPLACE else cmd.order_id)
    if cmd.op in (Op.ADD, Op.SNAP_ADD):
        changes = [((new.side, new.price), 0, new.size)]
    elif cmd.op == Op.REPLACE:
        source, target = (old.side, old.price), (new.side, new.price)
        changes = [(source, old.size, new.size)] if source == target else [
            (source, old.size, 0), (target, 0, new.size)
        ]
    else:
        changes = [((old.side, old.price), old.size-(new.size if new else 0), 0)]
    return [Leg(key, level(before, key), level(after, key), removed, added)
            for key, removed, added in changes]


class Episode:
    """Track the preceding sequence of visible changes, replaying it to audit totals."""

    def __init__(self, clock, seq, leg):
        self.opened = clock
        self.events = [(seq, Op.EXECUTE, leg)]

    def quantities(self):
        executed = fresh = migrated = cancelled = away = turnover = 0
        valley = self.events[0][2].after[0]
        for _, op, leg in self.events:
            valley = min(valley, leg.after[0])
            net = leg.after[0] - leg.before[0]
            unsettled = executed - fresh - migrated
            if op == Op.EXECUTE:
                executed += leg.removed
            elif op in (Op.CANCEL, Op.DELETE):
                cancelled -= net
            elif op == Op.ADD:
                fresh += min(unsettled, net)
            elif op == Op.REPLACE:
                migrated += min(unsettled, max(0, net))
                away += max(0, -net)
                turnover += min(leg.added, leg.removed)
        return valley, (executed, fresh, migrated, cancelled, away, turnover)

    def record(self, g, clock, reason=OPEN, closed_at=None):
        sequence = self.events[0][0]
        cursor = self.events[-1][0] if closed_at is None else closed_at
        valley, totals = self.quantities()
        return bits((reason, 3), (sequence, g.market.sequence_width),
                    (cursor, g.market.sequence_width), (clock-self.opened, g.age),
                    (self.events[0][2].before[0], g.depth), (valley, g.depth),
                    *((qty, g.totals) for qty in totals))


class Bank:
    def __init__(self):
        self.mode = "empty"
        self.generation = 0
        self.epoch = 0
        self.cursor = 0
        self.clock = 0
        self.levels = {}
        self.open = {}
        self.closed = {}

    def restart(self, epoch, seq):
        generation = self.generation + 1
        self.__init__()
        self.mode = "snapshot"
        self.epoch = epoch
        self.cursor = seq
        self.generation = generation

    def observe(self, g, pulse, op, legs, cursor, coverage):
        self.clock += int(pulse)
        for leg in legs:
            self.levels[leg.key] = leg.after

        new_episodes = []
        for leg in legs:
            if op == Op.EXECUTE and leg.key not in self.open:
                new_episodes.append(leg)

        changes = {leg.key: leg for leg in legs}
        for key, episode in tuple(self.open.items()):
            event = changes.get(key)
            if event:
                episode.events.append((cursor, op, event))
            _, totals = episode.quantities()
            executed, fresh, moved, *_ = totals
            outcome = NONE
            if max(totals) >= (1 << g.totals):
                episode.events.pop()
                outcome = OVERFLOW
            elif executed == fresh + moved:
                outcome = FILLED
            elif self.clock == episode.opened + g.horizon:
                outcome = EXPIRED
            if outcome:
                coverage[("episode", outcome)] += 1
                self.closed[key] = episode.record(g, self.clock, outcome, cursor)
                del self.open[key]
        for entry in new_episodes:
            self.open[entry.key] = Episode(self.clock, cursor, entry)
            coverage[("episode", OPEN)] += 1


@dataclass(frozen=True)
class Query:
    bank: int
    run: int
    epoch: int
    generation: int
    tag: int
    side: int
    price: int
    closed: int

    def columns(self, g):
        bank_w, price_w, _ = g.widths
        return ((self.bank, bank_w), (self.run, g.run), (self.epoch, g.market.epoch_width),
                (self.generation, g.generations), (self.tag, g.market.tag_width),
                (self.side, 1), (self.price, price_w), (self.closed, 1))


class Observer:
    def __init__(self, g, coverage):
        self.g = g
        self.coverage = coverage
        self.clear()

    def clear(self):
        self.banks = [Bank() for _ in range(self.g.market.banks)]
        self.run = self.loss = 0
        self.result = None

    def mask(self, live, epochs):
        return tuple(bool(self.run and b.mode == "live" and l and b.epoch == e)
                     for b, l, e in zip(self.banks, live, epochs))

    def answer(self, query, available):
        g = self.g
        _, _, order_w = g.widths
        valid_bank = query.bank in range(g.market.banks)
        bank = self.banks[query.bank] if valid_bank else Bank()
        status = 0
        if not valid_bank or query.price >= g.market.levels:
            status = OUT_OF_RANGE
        elif not self.run or query.run != self.run:
            status = WRONG_RUN
        elif not available[query.bank]:
            status = FENCED
        elif query.epoch != bank.epoch:
            status = WRONG_EPOCH
        elif query.generation not in (0, bank.generation):
            status = WRONG_GENERATION
        key = query.side, query.price
        quantity, count, record = 0, 0, 0
        if not status:
            quantity, count = bank.levels.get(key, (0, 0))
            entry = bank.open.get(key)
            record = bank.closed.get(key, 0) if query.closed else (
                entry.record(g, bank.clock) if entry else 0
            )
        request = replace(query, run=self.run, epoch=bank.epoch, generation=bank.generation)
        self.coverage[("query", status)] += 1
        return bits((status, 3), *request.columns(g), (bank.cursor, g.market.sequence_width),
                    (quantity, g.depth), (count, order_w), (record, g.record))

    def step(self, *, reset, live, epochs, tick, query, ready, run, observation, fault):
        g = self.g
        available = self.mask(live, epochs)
        offer_ready = not reset and (self.result is None or ready)
        valid = self.result is not None and not reset
        gold = bits((offer_ready, 1), (valid, 1), (0 if reset else lanes(available, 1), g.market.banks),
                    (0 if reset else lanes((b.generation for b in self.banks), g.generations),
                     g.market.banks*g.generations),
                    (0 if reset else self.loss, 32), (self.result if valid else 0, result_width(g)))
        if reset:
            self.clear()
            return gold, offer_ready
        if offer_ready:
            self.result = self.answer(query, available) if query else None
        elif query:
            self.coverage["held_query"] += 1
        attached_run = self.run or run
        for index, bank in enumerate(self.banks):
            cmd = None
            sequence = bank.cursor
            legs = []
            if observation is not None and observation[0].instrument == index and fault != 2:
                witnessed, epoch, reported = observation
                if witnessed.op == Op.SNAP_BEGIN:
                    if attached_run and bank.generation < (1 << g.generations)-1 and fault == 0:
                        bank.restart(epoch, witnessed.sequence)
                        continue
                    self.loss += 1
                    bank.mode = "empty"
                else:
                    next_sequence = (bank.cursor+1) & g.market.sequence_max
                    live_op = available[index] and witnessed.op <= Op.HEARTBEAT
                    boot_op = (bank.mode == "snapshot" and epochs[index] == bank.epoch and
                               witnessed.op in (Op.SNAP_ADD, Op.SNAP_END))
                    if (live_op or boot_op) and bank.epoch == epoch and witnessed.sequence == next_sequence and not fault:
                        cmd, sequence, legs = witnessed, witnessed.sequence, reported
                        if cmd.op == Op.SNAP_END:
                            bank.mode = "live"
                    else:
                        self.loss += 1
                        bank.mode = "empty"
            elif bank.mode == "live" and (not live[index] or epochs[index] != bank.epoch):
                bank.mode = "empty"

            if available[index]:
                bank.observe(g, tick, cmd.op if cmd else None, legs, sequence, self.coverage)
            else:
                for leg in legs:
                    bank.levels[leg.key] = leg.after
            bank.cursor = sequence
        self.run = attached_run
        return gold, offer_ready


def result_width(g):
    bank, price, order = g.widths
    m = g.market
    return (3 + bank + g.run + m.epoch_width + g.generations + m.tag_width +
            2 + price + m.sequence_width + g.depth + order + g.record)


class Campaign:
    def __init__(self, g, seed):
        self.g = g
        self.rng = Random(seed)
        self.coverage = Counter()
        self.native = Engine(g.market)
        self.observer = Observer(g, self.coverage)
        self.trace = []
        self.current_run = 0x51
        self.token = 0

    def step(self, cmd=None, query=None, *, tick=0, timer=0, r_ready=1, m_ready=1,
             q_ready=1, reset=0, fault=0):
        g = self.g
        m = g.market
        bank_w, price_w, id_w = g.widths
        old = dict(self.native.instruments[cmd.instrument].book.orders) if cmd and cmd.instrument < m.banks else {}
        stimulus = CycleInput(bool(reset), bool(tick), cmd, bool(r_ready), bool(q_ready))
        pins = self.native.cycle(stimulus).pins
        accepted = cmd if cmd and pins.source_ready else None
        ack = self.native.response if accepted else None
        witnessed = None
        if accepted and ack.status == Status.OK and accepted.op <= Op.SNAP_END:
            after = self.native.instruments[cmd.instrument].book.orders
            witnessed = (cmd, ack.epoch, native_legs(cmd, old, after))
            self.coverage[("native", int(cmd.op))] += 1
        if fault and witnessed is None and pins.source_ready:
            raise AssertionError("Can only inject over a genuine native witness")
        if witnessed and fault:
            self.coverage[("injection", fault)] += 1
        flow = lanes((leg.wire(g) for leg in witnessed[2]), g.leg) if witnessed else 0
        if witnessed and len(witnessed[2]) == 2:
            self.coverage["two_leg_replace"] += 1
        native = bits((pins.source_ready, 1), (pins.response is not None, 1),
                      (pins.response.status if pins.response else 0, 4),
                      (witnessed is not None, 1), (witnessed[1] if witnessed else 0, m.epoch_width),
                      (flow, 2*g.leg), (lanes(pins.live, 1), m.banks),
                      (0 if reset else lanes(pins.epochs, m.epoch_width), m.banks*m.epoch_width))
        watched, observer_ready = self.observer.step(
            reset=reset, live=pins.live, epochs=pins.epochs, tick=timer, query=query,
            ready=m_ready, run=self.current_run, observation=witnessed, fault=fault,
        )
        s = cmd or Command()
        q = query or Query(0, 0, 0, 0, 0, 0, 0, 0)
        drive = bits((reset, 1), (tick, 1), (timer, 1), (r_ready, 1),
                     (m_ready, 1), (q_ready, 1), (self.current_run, g.run), (fault, 2),
                     (cmd is not None, 1), (s.instrument, bank_w), (s.op, 4),
                     (s.sequence, m.sequence_width), (s.order_id, id_w), (s.new_id, id_w),
                     (s.side, 1), (s.price, price_w), (s.quantity, m.quantity_width),
                     (s.stat_index, 4), (s.tag, m.tag_width),
                     (query is not None, 1), *q.columns(g))
        self.trace.append((drive, native, watched))
        return pins.source_ready, observer_ready

    def command(self, op, bank=0, *, sequence=None, order_id=0, new_id=0, side=0, price=0, quantity=0, **edge):
        if sequence is None:
            sequence = self.native.instruments[bank].expected
        cmd = Command(bank, op, sequence, order_id, new_id, side, price, quantity)
        while not self.step(cmd, **edge)[0]:
            if edge.get("r_ready") == 0:
                edge = edge | {"r_ready": 1}

    def new_book(self, bank=0, *, entries=(), sequence=0):
        self.command(Op.SNAP_BEGIN, bank, sequence=sequence)
        for order, side, price, quantity in entries:
            self.command(Op.SNAP_ADD, bank, order_id=order, side=side, price=price, quantity=quantity)
        self.command(Op.SNAP_END, bank)

    def inquiry(self, bank=0, price=0, *, side=0, closed=0, run=None, epoch=None, generation=0,
                cmd=None, r_ready=1, m_ready=1, timer=0):
        self.token = (self.token+1) & ((1 << self.g.market.tag_width)-1)
        local_epoch = self.observer.banks[bank].epoch if bank < self.g.market.banks else 0
        query = Query(bank, self.current_run if run is None else run,
                      local_epoch if epoch is None else epoch, generation, self.token, side, price, closed)
        while not self.step(cmd=cmd, query=query, r_ready=r_ready, m_ready=m_ready, timer=timer)[1]:
            cmd, m_ready, timer = None, 1, 0

    def clocks(self, count, **edge):
        for _ in range(count):
            self.step(**edge)

    def baseline(self):
        cfg = self.g.market
        self.clocks(2, reset=1)
        self.inquiry(run=0)
        self.inquiry(price=cfg.levels)
        self.inquiry(bank=cfg.banks)
        self.new_book(sequence=cfg.sequence_max,
                      entries=[(0, 0, 0, min(24, cfg.quantity_max))])
        self.inquiry(epoch=0)
        self.inquiry(generation=2)
        self.inquiry()
        self.command(Op.EXECUTE, order_id=0, quantity=8)
        self.inquiry(m_ready=0)
        self.clocks(2, m_ready=0)
        self.clocks(self.g.horizon, timer=1, m_ready=0)
        self.inquiry(closed=1)
        self.command(Op.HEARTBEAT, sequence=(self.native.instruments[0].expected+1)&cfg.sequence_max)
        self.inquiry()
        self.new_book()

    def episodes(self):
        market = self.g.market
        first = 0, 0, 2, 20
        partner = 1, 0, 2, 40
        destination = 4, 0, 3, 18
        self.new_book(entries=[first, partner, destination], sequence=market.sequence_max-1)
        self.new_book(1, entries=[(0, 1, 2, 17)])
        self.command(Op.EXECUTE, order_id=0, quantity=12, timer=1)
        self.inquiry(price=2)
        self.command(Op.EXECUTE, order_id=4, quantity=6)
        self.command(Op.CANCEL, order_id=0, quantity=2)
        self.command(Op.REPLACE, order_id=1, new_id=2, price=2, quantity=43)
        self.inquiry(price=2)
        self.command(Op.REPLACE, order_id=0, new_id=1, price=3, quantity=12, timer=1)
        self.inquiry(price=2)
        self.inquiry(price=3, closed=1)
        self.command(Op.ADD, order_id=0, price=2, quantity=4)
        self.clocks(self.g.horizon-2, timer=1)
        self.command(Op.ADD, order_id=3, price=2, quantity=10, timer=1)
        self.inquiry(price=2, closed=1)
        self.inquiry(price=2)
        self.command(Op.EXECUTE, 1, order_id=0, quantity=3)
        self.inquiry(1, 2, side=1, m_ready=0)
        self.command(Op.CANCEL, 1, order_id=0, quantity=1, m_ready=0)
        self.clocks(self.g.horizon, timer=1, m_ready=0)
        self.inquiry(1, 2, side=1, closed=1)

        # This replace remains a valid native command. Its second audit leg is corrupted.
        self.command(Op.DELETE, order_id=3)
        self.command(Op.REPLACE, order_id=2, new_id=3, price=4, quantity=7, fault=1)
        self.inquiry(price=2)
        self.inquiry(price=4)
        self.inquiry(1, 2, side=1)
        self.new_book()
        self.command(Op.HEARTBEAT, fault=2)
        self.inquiry()
        self.command(Op.HEARTBEAT)
        self.inquiry()
        self.new_book()
        self.clocks(market.idle_ticks, tick=1)
        self.inquiry()
        self.inquiry(1, 2, side=1)
        self.new_book()
        self.new_book(1)
        next_input = Command(0, Op.ADD, self.native.instruments[0].expected, 0, 0, False, 2, 11)
        self.inquiry(price=2, cmd=next_input, m_ready=0)
        self.clocks(4, m_ready=0)
        self.inquiry(price=2)

    def overflow(self):
        g, market = self.g, self.g.market
        qty = market.quantity_max
        self.command(Op.SNAP_BEGIN, sequence=1)
        self.command(Op.SNAP_ADD, order_id=0, quantity=qty)
        self.command(Op.SNAP_END)
        self.command(Op.EXECUTE, order_id=0, quantity=1)
        for index in range(3):
            origin, target = (0, 1) if index % 2 == 0 else (1, 0)
            self.command(Op.REPLACE, order_id=origin, new_id=target, quantity=qty-1)
        self.inquiry(closed=1)

    def fences(self):
        g = self.g
        self.clocks(2, reset=1)
        self.current_run = 0x99
        self.new_book()
        first = self.observer.banks[0].generation
        epoch = self.observer.banks[0].epoch
        # The native epoch wraps while the observer, by design, cannot alias generations.
        for _ in range(1 << g.market.epoch_width):
            self.new_book()
        self.inquiry(epoch=epoch, generation=first)
        while self.observer.banks[0].generation < (1 << g.generations)-1:
            self.new_book()
        self.new_book()
        self.inquiry()
        self.inquiry(run=0x51, m_ready=0)
        self.clocks(2, reset=1, m_ready=0)
        self.current_run = 0x75
        for bank in range(g.market.banks):
            self.new_book(bank)

    def traffic(self, count):
        m = self.g.market
        for _ in range(count):
            bank = self.rng.randrange(m.banks)
            native = self.native.instruments[bank]
            occupied = tuple(native.book.orders)
            vacant = tuple(set(range(m.slots)) - set(occupied))
            rnd = self.rng.randrange
            if not occupied or (vacant and rnd(3) == 0):
                op = Op.ADD
                arguments = dict(order_id=self.rng.choice(vacant), side=rnd(2), price=rnd(m.levels),
                                 quantity=rnd(1, m.quantity_max+1))
            else:
                index = self.rng.choice(occupied)
                order = native.book.orders[index]
                choices = [Op.EXECUTE, Op.DELETE]
                if order.size > 1:
                    choices.append(Op.CANCEL)
                if vacant:
                    choices.append(Op.REPLACE)
                op = self.rng.choice(choices)
                maximum = order.size-1 if op == Op.CANCEL else order.size
                arguments = dict(order_id=index, quantity=rnd(1, maximum+1))
                if op == Op.REPLACE:
                    arguments.update(new_id=self.rng.choice(vacant), price=rnd(m.levels),
                                     quantity=rnd(1, m.quantity_max+1))
            self.command(op, bank, timer=rnd(3)==0, r_ready=rnd(4)!=0, q_ready=rnd(3)!=0, **arguments)
            if rnd(3) != 0:
                self.inquiry(bank, rnd(m.levels), side=rnd(2), closed=rnd(2), m_ready=rnd(4)!=0)
        self.clocks(4)


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("params", "build"))
    parser.add_argument("file", nargs="?", type=Path)
    parser.add_argument("--profile", choices=PROFILES, default="main")
    parser.add_argument("--seed", type=int, default=61577)
    parser.add_argument("--events", type=int, default=250)
    parser.add_argument("--wave", action="store_true")
    args = parser.parse_args()
    g = PROFILES[args.profile]
    if args.action == "params":
        print(" ".join(f"-Ptb_market_liquidity_native.{key}={val}" for key, val in g.params().items()))
        return
    fixture = Campaign(g, args.seed)
    fixture.baseline()
    if g.market.banks > 1:
        fixture.episodes()
        if not args.wave:
            fixture.overflow()
    if not args.wave:
        fixture.fences()
        fixture.traffic(args.events)
    fixture.clocks(4)
    args.file.parent.mkdir(parents=True, exist_ok=True)
    args.file.write_text("".join(f"{a:x} {b:x} {c:x}\n" for a,b,c in fixture.trace), encoding="ascii")
    statistics = dict(sorted((str(k), v) for k,v in fixture.coverage.items()))
    print(f"{args.profile}: {len(fixture.trace)} edges, {statistics}")


if __name__ == "__main__":
    main()
