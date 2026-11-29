"""Independent ownership and delta ledger for heterogeneous adapter credits."""

from dataclasses import dataclass
from enum import IntEnum


class GrantStatus(IntEnum):
    BOOKED = 0
    INVALID = 1
    OCCUPIED = 2
    EXHAUSTED = 3
    LIMITED = 4


class ReturnStatus(IntEnum):
    APPLIED = 0
    INVALID = 1
    STALE = 2
    REGRESSED = 3
    TOO_LARGE = 4
    DUPLICATE = 5


@dataclass(frozen=True)
class Reservation:
    slot: int
    lane: int
    run: int
    descriptors: int
    size: int
    tag: int
    payload: int


@dataclass(frozen=True)
class Progress:
    slot: int
    run: int
    generation: int
    mask: int
    descriptors: int
    size: int
    tag: int


@dataclass
class Lease:
    generation: int
    request: Reservation
    descriptor_progress: int = 0
    byte_progress: int = 0
    published: bool = False

    @property
    def remaining(self):
        return (self.request.descriptors - self.descriptor_progress,
                self.request.size - self.byte_progress)


class Ledger:
    def __init__(self, lanes, slots, generation_max, port, lane):
        self.lanes = lanes
        self.slots = slots
        self.generation_max = generation_max
        self.port_capacity = port
        self.lane_capacity = lane
        self.reset()

    def reset(self):
        self.live = {}
        self.generations = [0] * self.slots

    def used(self, lane=None):
        amounts = [lease.remaining for lease in self.live.values()
                   if lane is None or lease.request.lane == lane]
        return tuple(sum(record[axis] for record in amounts) for axis in range(2))

    def publish(self, request, status, generation, blocked):
        if status == GrantStatus.BOOKED:
            lease = self.live[request.slot]
            assert lease.generation == generation and not blocked
            lease.published = True

    def reserve(self, request):
        slot, lane = request.slot, request.lane
        if (slot >= self.slots or lane >= self.lanes or
                not (request.run and request.descriptors and request.size)):
            return request, GrantStatus.INVALID, 0, 0
        if slot in self.live:
            return request, GrantStatus.OCCUPIED, 0, 0
        if self.generations[slot] == self.generation_max:
            return request, GrantStatus.EXHAUSTED, 0, 0
        demand = (request.descriptors, request.size)
        checks = [(self.used(), self.port_capacity), (self.used(lane), self.lane_capacity)]
        violations = [used[i] + demand[i] > limit[i] for used, limit in checks for i in range(2)]
        blocked = sum(bit << index for index, bit in enumerate(violations))
        if blocked:
            return request, GrantStatus.LIMITED, 0, blocked
        self.generations[slot] += 1
        generation = self.generations[slot]
        self.live[slot] = Lease(generation, request)
        return request, GrantStatus.BOOKED, generation, 0

    def progress(self, update):
        def error(status):
            return update, status, 0, 0, False

        if (update.slot >= self.slots or update.mask == 0 or
                (update.descriptors and not (update.mask & 1)) or
                (update.size and not (update.mask & 2))):
            return error(ReturnStatus.INVALID)
        lease = self.live.get(update.slot)
        if (lease is None or not lease.published or lease.request.run != update.run or
                lease.generation != update.generation):
            return error(ReturnStatus.STALE)
        desc = update.descriptors if update.mask & 1 else lease.descriptor_progress
        size = update.size if update.mask & 2 else lease.byte_progress
        if desc > lease.request.descriptors or size > lease.request.size:
            return error(ReturnStatus.TOO_LARGE)
        delta_d, delta_b = desc - lease.descriptor_progress, size - lease.byte_progress
        if delta_d < 0 or delta_b < 0:
            return error(ReturnStatus.REGRESSED)
        if delta_d == delta_b == 0:
            return error(ReturnStatus.DUPLICATE)
        lease.descriptor_progress, lease.byte_progress = desc, size
        closed = lease.remaining == (0, 0)
        if closed:
            del self.live[update.slot]
        return update, ReturnStatus.APPLIED, delta_d, delta_b, closed
