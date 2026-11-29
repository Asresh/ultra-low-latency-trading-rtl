"""Behavioral lane migration and physical lease provenance."""

from collections import deque
from dataclasses import dataclass

from vector_credit_model import Progress
from vector_scheduler_model import lanes, pack


@dataclass(frozen=True)
class Migration:
    lane: int
    run: int
    epoch: int
    enabled: bool
    path: int


@dataclass(frozen=True)
class Completion:
    path: int
    epoch: int
    progress: Progress


@dataclass(frozen=True)
class Offer:
    booking: object
    generation: int
    epoch: int


class Failover:
    def __init__(self, g, paths, epoch_width):
        self.g = g
        self.paths = paths
        self.epoch_width = epoch_width
        self.reset(0)

    def reset(self, run):
        self.run = run
        self.epoch = [1] * self.g.lanes
        self.route = [lane % self.paths for lane in range(self.g.lanes)]
        self.enabled = [True] * self.g.lanes
        self.queues = [deque() for _ in self.route]
        self.cursor = [0] * self.paths
        self.held = [None] * self.paths
        self.occupied = {}
        self.sent = {}
        self.cfg = self.ack = self.waiting = None

    @property
    def path_width(self):
        return self.paths.bit_length()

    def migration(self, cmd):
        known = cmd.lane < self.g.lanes
        if not known or (cmd.enabled and cmd.path >= self.paths) or (not cmd.enabled and cmd.path):
            return 1
        if not self.run or self.run != cmd.run or self.epoch[cmd.lane] != cmd.epoch:
            return 2
        if self.enabled[cmd.lane] == cmd.enabled and self.route[cmd.lane] == cmd.path:
            return 4
        if self.epoch[cmd.lane] == (1 << self.epoch_width) - 1:
            return 3
        return 0

    def return_status(self, completion):
        p = completion.progress
        if p.slot >= self.g.slots or completion.path >= self.paths or completion.epoch == 0:
            return 1
        if p.slot not in self.sent or p.run != self.run or p.generation != self.occupied[p.slot][1]:
            return 2
        if self.sent[p.slot] != (completion.path, completion.epoch):
            return 6
        return None

    def pins(self, reset, native_grant, native_ack, cmd, cfg_ready, tx_ready, completion, ack_ready):
        g = self.g
        room = self.ack is None or ack_ready
        cfg_room = self.cfg is None or cfg_ready
        native_ack_ready = not reset and self.waiting is not None and room
        native_return_ready = native_ack is None or native_ack_ready

        offers = [None] * self.paths
        native_grant_ready = False
        if native_grant:
            order, status, generation, _ = native_grant
            native_grant_ready = status != 0 or (
                order.slot < g.slots and order.lane < g.lanes and order.run == self.run != 0
                and generation != 0 and order.descriptors != 0 and order.size != 0
                and order.slot not in self.occupied
            )
        # When native grant valid is low, its data retain the previous
        # booking. The top-level model masks ready in those cycles.
        if reset:
            return (False, False, None, offers, False, None, False, None, {}, None)

        previous_cfg, previous_ack = self.cfg, self.ack
        observable = (lanes(map(len, self.queues), g.slots.bit_length()),
                      lanes(self.epoch, self.epoch_width), lanes(self.route, self.path_width),
                      lanes(self.enabled, 1), sum(1 << slot for slot in self.occupied),
                      sum(1 << slot for slot in self.sent),
                      sum(1 << path for path, row in enumerate(self.held) if row))
        if cfg_ready:
            self.cfg = None
        changed = False
        if cmd and cfg_room:
            result = self.migration(cmd)
            if result == 0:
                self.enabled[cmd.lane] = cmd.enabled
                self.route[cmd.lane] = cmd.path
                self.epoch[cmd.lane] += 1
                changed = True
            values = ((self.epoch[cmd.lane], self.enabled[cmd.lane], self.route[cmd.lane])
                      if cmd.lane < g.lanes else (0, False, 0))
            self.cfg = (result, cmd.lane, self.run, *values)

        locked_lanes = {row.booking.lane for row in self.held if row}
        for path in range(self.paths):
            if self.held[path]:
                offers[path] = self.held[path]
                continue
            choices = list(range(self.cursor[path], g.lanes)) + list(range(self.cursor[path]))
            for lane in choices:
                if self.route[lane] == path and self.enabled[lane] and lane not in locked_lanes and self.queues[lane]:
                    slot = self.queues[lane][0]
                    order, generation = self.occupied[slot]
                    offers[path] = Offer(order, generation, self.epoch[lane])
                    break

        route_status = self.return_status(completion) if completion else 1
        return_ready = room and self.waiting is None and (
            route_status is not None or native_return_ready)
        pending_progress = completion.progress if completion and return_ready and route_status is None else None
        if ack_ready:
            self.ack = None
        if completion and return_ready:
            if route_status is None:
                self.waiting = completion
            else:
                self.ack = (completion, route_status, 0, 0, False)
        if native_ack and native_ack_ready:
            p, status, d, b, closed = native_ack
            expected = self.waiting.progress
            assert p == expected
            self.ack = (self.waiting, status, d, b, closed)
            self.waiting = None
            if closed:
                del self.occupied[p.slot]
                del self.sent[p.slot]

        count_sent = 0
        for path, row in enumerate(offers):
            if row is None:
                continue
            if tx_ready & (1 << path):
                order = row.booking
                assert order.slot not in self.sent
                assert self.queues[order.lane].popleft() == order.slot
                self.sent[order.slot] = (path, row.epoch)
                self.held[path] = None
                self.cursor[path] = (order.lane + 1) % g.lanes
                count_sent += 1
            else:
                self.held[path] = row
        if native_grant and native_grant_ready and native_grant[1] == 0:
            order, _, generation, _ = native_grant
            self.occupied[order.slot] = (order, generation)
            self.queues[order.lane].append(order.slot)

        stats = {"migrations": int(changed), "sent": count_sent,
                 "dual_send": int(count_sent > 1), "return_rejections": int(bool(completion and
                  return_ready and route_status is not None)), "old_path_offer": sum(
                  row is not None and row.epoch != self.epoch[row.booking.lane] for row in offers)}
        return (native_grant_ready, cfg_room, previous_cfg, offers, return_ready, previous_ack,
                native_ack_ready, pending_progress, stats, observable)

    def offers_wire(self, offers):
        g = self.g
        values = []
        for row in offers:
            if row is None:
                values.append(0)
            else:
                p = row.booking
                values.append(pack((1, 1), (p.slot, g.slots.bit_length()),
                                   (p.lane, g.lanes.bit_length()), (p.run, g.rw), (row.generation, g.gw),
                                   (row.epoch, self.epoch_width), (p.descriptors, g.dw), (p.size, g.bw),
                                   (p.tag, 16), (p.payload, g.payload_w)))
        width = 1 + g.slots.bit_length() + g.lanes.bit_length() + g.rw + g.gw + self.epoch_width + g.dw + g.bw + 16 + g.payload_w
        return lanes(values, width)

    def command_wire(self, cmd):
        if cmd is None:
            return 0
        return pack((cmd.lane, self.g.lanes.bit_length()), (cmd.run, self.g.rw),
                    (cmd.epoch, self.epoch_width), (cmd.enabled, 1), (cmd.path, self.path_width))

    def cfg_wire(self, reply):
        if reply is None:
            return 0
        status, lane, run, epoch, enabled, path = reply
        return pack((1, 1), (status, 3), (lane, self.g.lanes.bit_length()), (run, self.g.rw),
                    (epoch, self.epoch_width), (enabled, 1), (path, self.path_width))

    def completion_wire(self, completion):
        if completion is None:
            return 0
        p = completion.progress
        g = self.g
        return pack((completion.path, self.path_width), (completion.epoch, self.epoch_width),
                    (p.slot, g.slots.bit_length()), (p.run, g.rw), (p.generation, g.gw), (p.mask, 2),
                    (p.descriptors, g.dw), (p.size, g.bw), (p.tag, 16))

    def ack_wire(self, ack):
        if ack is None:
            return 0
        completion, status, d, b, closed = ack
        p = completion.progress
        g = self.g
        return pack((1, 1), (status, 3), (completion.path, self.path_width), (completion.epoch, self.epoch_width),
                    (p.slot, g.slots.bit_length()), (p.run, g.rw), (p.generation, g.gw), (p.tag, 16),
                    (d, g.dw), (b, g.bw), (closed, 1))
