"""Native scheduler pin vectors using unbounded Python histories and FIFO queues."""

from __future__ import annotations

from argparse import ArgumentParser
from collections import Counter, deque
from dataclasses import dataclass
from pathlib import Path
from random import Random

ADMITTED, EXPIRED, DISABLED, IMPOSSIBLE, CLOCK_FAULT = range(5)
TICK_BITS, COST_BITS, EPOCH_BITS, DATA_BITS, HISTORY_LOG = 8, 5, 4, 16, 3
LAST_TICK = (1 << TICK_BITS) - 1
SPAN = 1 << HISTORY_LOG
MAX_EPOCH = (1 << EPOCH_BITS) - 1


@dataclass(frozen=True)
class Offer:
    session: int
    cost: int
    tag: int
    data: int
    earliest: int
    expiry: int

    def fields(self):
        return self.session, self.cost, self.tag, self.data, self.earliest, self.expiry


@dataclass(frozen=True)
class Control:
    private: int
    session: int
    enable: int
    window: int
    limit: int
    epoch: int

    def fields(self):
        return self.private, self.session, self.enable, self.window, self.limit, self.epoch


@dataclass
class Pending:
    offer: Offer
    attempts: int = 0
    blocked_at: int | None = None
    retry: int | None = None


@dataclass(frozen=True)
class Receipt:
    status: int
    epoch: int
    tick: int
    port_usage: int = 0
    private_usage: int = 0
    blocked: int = 0
    retry: int | None = None


@dataclass(frozen=True)
class Pins:
    reset: int
    tick: int
    audit_ready: int
    tx_ready: int
    cfg_ready: int
    offer: Offer | None = None
    control: Control | None = None


class Oracle:
    def __init__(self, sessions, depth):
        self.sessions = sessions
        self.depth = depth
        self.events = Counter()
        self.clear()

    def clear(self):
        self.wait = [deque() for _ in range(self.sessions)]
        self.audit = [None] * self.sessions
        self.frame = [None] * self.sessions
        self.cursor = self.epoch = 0
        self.edge = self.reply = self.control_receipt = None
        self.previous = None
        self.time_fault = False
        self.profile = [(0, 0)] * (self.sessions + 1)
        self.history = []

    def load(self, session, tick, window):
        return sum(cost for time, owner, cost in self.history
                   if tick - window < time <= tick and (session is None or owner == session))

    def admission(self, offer, tick):
        port, own = self.profile[0], self.profile[offer.session + 1]
        if not port[0] or not own[0]:
            return Receipt(DISABLED, self.epoch, tick)

        def loads(at):
            return self.load(None, at, port[0]), self.load(offer.session, at, own[0])

        port_usage, own_usage = loads(tick)
        blocked = int(port_usage + offer.cost > port[1]) | (
            int(own_usage + offer.cost > own[1]) << 1)
        if offer.cost > min(port[1], own[1]):
            return Receipt(IMPOSSIBLE, self.epoch, tick, port_usage, own_usage, blocked)
        if not blocked:
            self.history.append((tick, offer.session, offer.cost))
            return Receipt(ADMITTED, self.epoch, tick, port_usage, own_usage)

        retry = next(at for at in range(tick + 1, tick + SPAN + 1)
                     if all(usage + offer.cost <= limit
                            for usage, limit in zip(loads(at), (port[1], own[1]))))
        return Receipt(-1, self.epoch, tick, port_usage, own_usage, blocked,
                       retry if retry <= LAST_TICK else None)

    def configuration(self, command):
        key_ok = command.session < self.sessions if command.private else command.session == 0
        shape_ok = (1 <= command.window <= SPAN and command.limit > 0) if command.enable else (
            command.window == 0 and command.limit == 0)
        if not key_ok or not shape_ok:
            return 1, self.epoch
        if self.epoch != command.epoch:
            return 2, self.epoch
        if self.epoch == MAX_EPOCH:
            return 3, self.epoch
        self.epoch += 1
        self.profile[command.session + 1 if command.private else 0] = command.window, command.limit
        return 0, self.epoch

    def choose(self, pins, clock_fault):
        for offset in range(self.sessions):
            lane = (self.cursor + offset) % self.sessions
            if not self.wait[lane]:
                continue
            if self.audit[lane] and not (pins.audit_ready >> lane & 1):
                continue
            if self.frame[lane] and not (pins.tx_ready >> lane & 1):
                continue
            head = self.wait[lane][0]
            if clock_fault or pins.tick >= head.offer.expiry:
                status = CLOCK_FAULT if clock_fault else EXPIRED
                return lane, Receipt(status, self.epoch, pins.tick)
            due = (head.blocked_at != self.epoch or
                   head.retry is not None and pins.tick >= head.retry)
            if due and pins.tick >= head.offer.earliest:
                return lane, None
        return None, None

    def step(self, pins):
        clock_fault = self.time_fault or (self.previous is not None and pins.tick < self.previous)
        cfg_ready = not pins.reset and self.edge is None and (
            self.control_receipt is None or pins.cfg_ready)
        cfg_accepted = cfg_ready and pins.control is not None
        next_edge, next_reply = None, None
        retire_lane, retirement = None, None
        limited = None

        if self.edge is not None:
            lane, tick = self.edge
            next_reply = lane, self.admission(self.wait[lane][0].offer, tick)
        elif self.reply is not None:
            lane, receipt = self.reply
            if receipt.status < 0:
                limited = lane, receipt
            else:
                retire_lane, retirement = lane, receipt
        elif not pins.reset:
            lane, receipt = self.choose(pins, clock_fault)
            if receipt is not None:
                retire_lane, retirement = lane, receipt
                self.cursor = (lane + 1) % self.sessions
            elif lane is not None and not cfg_accepted:
                next_edge = lane, pins.tick
                self.cursor = (lane + 1) % self.sessions

        offer = pins.offer
        malformed = offer is not None and (
            offer.session >= self.sessions or not offer.cost or offer.earliest >= offer.expiry
            or offer.expiry <= pins.tick or clock_fault)
        # s_ready is observable while valid is low, with all offer fields then driven as zero.
        s_ready = not pins.reset and (
            offer is None or malformed or len(self.wait[offer.session]) < self.depth
            or retire_lane == offer.session)
        rejected = bool(s_ready and malformed)
        control_valid = not pins.reset and self.control_receipt is not None
        control_output = (s_ready, rejected, not pins.reset and clock_fault, cfg_ready, self.epoch,
                          control_valid, *(self.control_receipt if control_valid else (0, 0)))
        peer_outputs = []
        for lane, queue in enumerate(self.wait):
            head = queue[0] if queue else None
            parked = head is not None and head.blocked_at is not None
            audit = self.audit[lane] if not pins.reset else None
            frame = self.frame[lane] if not pins.reset else None
            identity = (audit or frame)[:3] if audit or frame else (0, 0, 0)
            peer_outputs.append((len(queue), parked, parked and head.retry is not None,
                                 head.retry if parked and head.retry is not None else 0,
                                 audit is not None, frame is not None, *identity,
                                 *(audit[3:] if audit else (0,) * 5), frame[3] if frame else 0))

        if pins.reset:
            self.clear()
            return control_output, peer_outputs
        if self.control_receipt is not None and pins.cfg_ready:
            self.control_receipt = None
        if cfg_accepted:
            self.control_receipt = self.configuration(pins.control)
            self.events['config', self.control_receipt[0]] += 1
        for lane in range(self.sessions):
            if self.audit[lane] and (pins.audit_ready >> lane & 1):
                self.audit[lane] = None
            if self.frame[lane] and (pins.tx_ready >> lane & 1):
                self.frame[lane] = None
                self.events['transmit', lane] += 1

        if limited is not None:
            lane, receipt = limited
            head = self.wait[lane][0]
            head.blocked_at, head.retry = receipt.epoch, receipt.retry
            self.events['retry', head.offer.tag, receipt.retry] += 1
        if next_edge:
            head = self.wait[next_edge[0]][0]
            if head.blocked_at is not None and head.blocked_at != self.epoch:
                self.events['epoch_wake', head.offer.tag, pins.tick] += 1
            head.attempts = min(255, head.attempts + 1)
        if retirement:
            lane = retire_lane
            if (offer is not None and not rejected and offer.session == lane
                    and len(self.wait[lane]) == self.depth):
                self.events['full_replace'] += 1
            if any(frame is not None for other, frame in enumerate(self.frame) if other != lane):
                self.events['peer_clears'] += 1
            head = self.wait[lane].popleft()
            entry, receipt = head.offer, retirement
            identity = entry.tag, receipt.epoch, receipt.tick
            self.audit[lane] = (*identity, receipt.status, receipt.port_usage,
                                receipt.private_usage, receipt.blocked, head.attempts)
            self.events['terminal', entry.tag, receipt.status] += 1
            self.events['terminal_tick', entry.tag, receipt.status, receipt.tick] += 1
            if receipt.status == ADMITTED:
                self.frame[lane] = (*identity, entry.data)
        if offer is not None and s_ready:
            if rejected:
                self.events['reject'] += 1
            else:
                self.wait[offer.session].append(Pending(offer))
        if offer is not None and not s_ready:
            self.events['input_backpressure'] += 1
        self.time_fault, self.previous = clock_fault, pins.tick
        self.edge, self.reply = next_edge, next_reply
        return control_output, peer_outputs


def encode(values, widths):
    word = 0
    assert len(values) == len(widths)
    for value, width in zip(values, widths):
        assert 0 <= value < 1 << width, (values, widths)
        word = (word << width) | value
    return f'{word:x}'


class Tape:
    def __init__(self, sessions, depth):
        self.sessions = sessions
        self.oracle = Oracle(sessions, depth)
        self.bits = sessions.bit_length()
        self.count_bits = depth.bit_length()
        self.peers = (1 << sessions) - 1
        self.rows = []

    def drive(self, tick, *, reset=0, offer=None, control=None, audit=None, tx=None, cfg=1, clocks=1):
        for _ in range(clocks):
            pins = Pins(reset, tick, self.peers if audit is None else audit,
                        self.peers if tx is None else tx, cfg, offer, control)
            observed, peers = self.oracle.step(pins)
            values = (pins.reset, pins.tick, pins.audit_ready, pins.tx_ready, pins.cfg_ready,
                      offer is not None, *(offer.fields() if offer else (0,) * 6),
                      control is not None, *(control.fields() if control else (0,) * 6))
            input_widths = (1, TICK_BITS, self.sessions, self.sessions, 1, 1, self.bits,
                            COST_BITS, 16, DATA_BITS, TICK_BITS, TICK_BITS, 1, 1, self.bits, 1,
                            HISTORY_LOG + 1, COST_BITS, EPOCH_BITS)
            control_widths = (1, 1, 1, 1, EPOCH_BITS, 1, 2, EPOCH_BITS)
            sum_bits = COST_BITS + HISTORY_LOG + 1
            peer_widths = (self.count_bits, 1, 1, TICK_BITS, 1, 1, 16, EPOCH_BITS, TICK_BITS,
                           3, sum_bits, sum_bits, 2, 8, DATA_BITS)
            row = [encode(values, input_widths), encode(observed, control_widths)]
            row += [encode(peer, peer_widths) for peer in peers]
            self.rows.append(' '.join(row))
        return bool(observed[0]), bool(observed[3])


def directed(tape):
    def install(tick, window=8, port_limit=10, own_limit=6):
        tape.drive(tick, reset=1, clocks=2)
        tape.drive(tick, control=Control(0, 0, 1, window, port_limit, 0))
        for lane in range(tape.sessions):
            tape.drive(tick, control=Control(1, lane, 1, 8,
                                             own_limit if lane == 0 else 10, lane + 1))
        tape.drive(tick)

    def offer(tick, lane, tag, cost, expiry, *, earliest=None, tx=None, clocks=4):
        tape.drive(tick, offer=Offer(lane, cost, tag, 0xA000 + tag,
                                    tick if earliest is None else earliest, expiry), tx=tx)
        tape.drive(tick, clocks=clocks, tx=tx)

    install(0, window=4)
    offer(10, 0, 1, 6, 50)
    offer(11, 0, 2, 4, 50)
    if tape.sessions > 1:
        # Another peer gets admitted without waiting for session 0. Its outstanding
        # TX mailbox later stays stalled while session 0 recalculates and passes.
        offer(17, 1, 3, 8, 50, tx=1)
        tape.drive(18, clocks=4, tx=1)
        tape.drive(19, control=Control(0, 0, 1, 4, 12, tape.sessions + 1), tx=1)
        tape.drive(19, clocks=5, tx=1)
        offer(19, 0, 4, 5, 23, tx=1)
        tape.drive(23, clocks=4, tx=1)
        tape.drive(23, clocks=2)
    else:
        tape.drive(18, clocks=5)

    install(240, port_limit=6)
    offer(250, 0, 5, 6, 254)
    offer(251, 0, 6, 1, 255)
    tape.drive(255, clocks=4)

    install(0)
    offer(7, 0, 7, 2, 20, earliest=9)
    tape.drive(6, offer=Offer(0, 1, 8, 0, 6, 20), clocks=4)
    tape.drive(10, clocks=3)

    install(0)
    tape.drive(7, offer=Offer(0, 1, 9, 0xA009, 7, 8), tx=0)
    tape.drive(7, tx=0)   # Probe before the exclusive expiry edge.
    tape.drive(8, tx=0)   # Debit the pinned tick even though the live clock advanced.
    tape.drive(6, tx=0, clocks=4)  # Publish the accepted grant across a later rollback.
    tape.drive(7, clocks=3)

    install(0)
    for position in range(tape.oracle.depth):
        tape.drive(2, offer=Offer(0, 1, 30 + position, 0x2000 + position, 6, 10))
    replacement = Offer(0, 1, 20, 0xA020, 10, 20)
    ready, _ = tape.drive(3, offer=replacement, clocks=2)
    assert not ready
    ready, _ = tape.drive(10, offer=replacement)
    assert ready
    tape.drive(10, clocks=tape.oracle.depth + 5)

    events = tape.oracle.events
    assert events['terminal_tick', 9, ADMITTED, 7] == 1
    assert events['full_replace'] == 1
    assert events['terminal', 20, ADMITTED] == 1
    assert events['retry', 2, 18] == 1
    assert events['terminal', 2, ADMITTED] == 1
    assert events['retry', 6, None] == 1
    assert events['terminal', 6, EXPIRED] == 1
    assert events['terminal', 7, CLOCK_FAULT] == 1
    if tape.sessions > 1:
        assert events['retry', 2, 21] == 1
        assert events['epoch_wake', 2, 19] == 1
        assert events['terminal', 4, EXPIRED] == 1
        assert events['peer_clears'] >= 2


def randomized(tape, seed, cycles):
    rng = Random(seed)
    for trial in range(cycles):
        tick = 0
        offered = control = None
        tape.drive(tick, reset=1, clocks=2)
        tape.drive(tick, control=Control(0, 0, 1, rng.randrange(1, 9), 14, 0))
        for lane in range(tape.sessions):
            tape.drive(tick, control=Control(1, lane, 1, rng.randrange(1, 9), 9, lane + 1))
        for cycle in range(120):
            if rng.random() < 0.32:
                tick += rng.randrange(1, 4)
            if offered is None and rng.random() < 0.66:
                earliest = tick + rng.randrange(7)
                expiry = earliest + rng.randrange(15)
                offered = Offer(rng.randrange(tape.sessions + (rng.random() < 0.06)),
                                rng.randrange(12), 200 + 120 * trial + cycle, rng.getrandbits(16),
                                earliest, expiry)
            if control is None and rng.random() < 0.16:
                private = rng.random() < 0.75
                in_range = rng.random() < 0.85
                lane = 0 if not private and in_range else rng.randrange(tape.sessions + 1)
                enable = rng.random() < 0.88
                epoch = tape.oracle.epoch if rng.random() < 0.85 else rng.randrange(MAX_EPOCH + 1)
                control = Control(private, lane, enable, rng.randrange(1, 9) if enable else 0,
                                  rng.randrange(4, 16) if enable else 0, epoch)
            audit = rng.randrange(tape.peers + 1) if rng.random() < 0.45 else tape.peers
            tx = rng.randrange(tape.peers + 1) if rng.random() < 0.72 else tape.peers
            ready, cfg = tape.drive(tick, offer=offered, control=control, audit=audit,
                                    tx=tx, cfg=rng.random() < 0.65)
            if ready:
                offered = None
            if cfg:
                control = None


def main():
    parser = ArgumentParser(description=__doc__)
    parser.add_argument('destination', type=Path)
    parser.add_argument('--sessions', type=int, default=3)
    parser.add_argument('--depth', type=int, default=3)
    parser.add_argument('--seed', type=int, default=3381)
    parser.add_argument('--trials', type=int, default=35)
    args = parser.parse_args()
    tape = Tape(args.sessions, args.depth)
    directed(tape)
    randomized(tape, args.seed, args.trials)
    if args.trials:
        events = tape.oracle.events
        assert events['input_backpressure'] and events['reject']
        assert events['config', 0] and events['config', 1] and events['config', 2]
    args.destination.write_text('\n'.join(tape.rows) + '\n')
    print(f'{len(tape.rows)} cycles, {args.sessions} sessions, {args.depth} entries per session')


if __name__ == '__main__':
    main()
