"""Cycle-level oracle and held-source traffic for the banked DMA memory fabric."""

from __future__ import annotations

from collections import Counter, deque
from dataclasses import dataclass
from random import Random


@dataclass(frozen=True)
class Address:
    byte: int
    length: int  # AXI's zero-based burst beat count


@dataclass(frozen=True)
class WriteBeat:
    data: int
    mask: int
    last: bool


def bitmask(flags):
    return sum(int(flag) << bank for bank, flag in enumerate(flags))


def packed(values, width):
    return sum(value << (bank * width) for bank, value in enumerate(values))


@dataclass(frozen=True)
class Offer:
    reset: bool
    addresses_read: tuple[Address | None, ...]
    ready_readers: int
    addresses_write: tuple[Address | None, ...]
    beats_write: tuple[WriteBeat | None, ...]
    ready_completions: int
    sink_ar: bool
    sink_aw: bool
    sink_w: bool
    response_read: bool | None
    response_write: bool

    def words(self):
        def pack_addresses(items):
            return (
                bitmask(record is not None for record in items),
                packed((record.byte if record else 0 for record in items), 64),
                packed((record.length if record else 0 for record in items), 8),
            )

        data_write = (
            bitmask(beat is not None for beat in self.beats_write),
            packed((beat.data if beat else 0 for beat in self.beats_write), 64),
            packed((beat.mask if beat else 0 for beat in self.beats_write), 8),
            bitmask(beat is not None and beat.last for beat in self.beats_write),
        )
        return (
            self.reset, *pack_addresses(self.addresses_read), self.ready_readers,
            *pack_addresses(self.addresses_write), *data_write, self.ready_completions,
            self.sink_ar, self.sink_aw, self.sink_w, self.response_read is not None,
            self.response_read or False, self.response_write,
        )


@dataclass(frozen=True)
class Observe:
    read_pushes: int = 0
    read_pulls: int = 0
    write_pushes: int = 0
    write_pulls: int = 0
    write_responses: int = 0
    read_address: Address | None = None
    write_address: Address | None = None
    write_beat: WriteBeat | None = None
    take_read: bool = False
    take_response: bool = False
    read_quarantine: bool = False
    write_quarantine: bool = False

    def words(self):
        return (
            self.read_pushes, self.read_pulls, self.write_pushes, self.write_pulls, self.write_responses,
            self.read_address is not None, self.read_address.byte if self.read_address else 0,
            self.read_address.length if self.read_address else 0, self.take_read,
            self.write_address is not None, self.write_address.byte if self.write_address else 0,
            self.write_address.length if self.write_address else 0, self.write_beat is not None,
            self.write_beat.data if self.write_beat else 0, self.write_beat.mask if self.write_beat else 0,
            self.write_beat.last if self.write_beat else False, self.take_response,
            self.read_quarantine, self.write_quarantine,
        )


class Leases:
    """The tail of the service deque is the most recently finished bank."""

    def __init__(self, banks):
        self.order = deque(range(banks))
        self.bound = None

    def choose(self, requests):
        if self.bound is None:
            self.bound = next((bank for bank in self.order if requests[bank] is not None), None)
        return self.bound

    def release(self):
        while self.order[0] != self.bound:
            self.order.rotate(-1)
        self.order.rotate(-1)
        self.bound = None


class Oracle:
    def __init__(self, banks):
        self.banks = banks
        self.reset()

    def reset(self):
        self.read_lease = Leases(self.banks)
        self.write_lease = Leases(self.banks)
        self.read_burst = deque()
        self.write_phase = "address"
        self.read_quarantined = False
        self.write_quarantined = False

    def step(self, offer):
        if offer.reset:
            sample = Observe(read_quarantine=self.read_quarantined, write_quarantine=self.write_quarantined)
            self.reset()
            return sample
        fields = {
            "read_quarantine": self.read_quarantined,
            "write_quarantine": self.write_quarantined,
        }
        if not self.read_quarantined:
            target = self.read_lease.choose(offer.addresses_read)
            if self.read_burst:
                reader = 1 << target
                fields["take_read"] = bool(offer.ready_readers & reader)
                if offer.response_read is not None:
                    fields["read_pulls"] = reader
                    if fields["take_read"]:
                        if self.read_burst.popleft() != offer.response_read:
                            self.read_quarantined = True
                        elif not self.read_burst:
                            self.read_lease.release()
            else:
                if target is not None:
                    fields["read_address"] = offer.addresses_read[target]
                    if offer.sink_ar:
                        fields["read_pushes"] = 1 << target
                        if fields["read_address"]:
                            self.read_burst.extend([False] * fields["read_address"].length + [True])
                if offer.response_read is not None:
                    self.read_quarantined = True

        if not self.write_quarantined:
            target = self.write_lease.choose(offer.addresses_write)
            if self.write_phase == "response":
                writer = 1 << target
                fields["take_response"] = bool(offer.ready_completions & writer)
                if offer.response_write:
                    fields["write_responses"] = writer
                    if fields["take_response"]:
                        self.write_phase = "address"
                        self.write_lease.release()
            else:
                if offer.response_write:
                    self.write_quarantined = True
                if target is not None:
                    if self.write_phase == "address":
                        fields["write_address"] = offer.addresses_write[target]
                        if offer.sink_aw:
                            fields["write_pushes"] = 1 << target
                            if fields["write_address"]:
                                self.write_phase = "payload"
                    else:
                        fields["write_beat"] = beat = offer.beats_write[target]
                        if offer.sink_w:
                            fields["write_pulls"] = 1 << target
                            if beat and beat.last:
                                self.write_phase = "response"
        return Observe(**fields)


class Traffic:
    """Drive stable per-bank sources and a delayed address-ordered memory peer."""

    def __init__(self, banks, seed):
        self.banks = banks
        self.rng = Random(seed)
        self.metrics = Counter()
        self.reset()

    def reset(self):
        self.reads = [None] * self.banks
        self.writes = [None] * self.banks
        self.write_packets = [deque() for _ in range(self.banks)]
        self.wait_read = [False] * self.banks
        self.wait_b = [False] * self.banks
        self.read_backlog = deque()
        self.visible_read = None
        self.pending_b = False
        self.visible_b = False

    def address(self, bank):
        return Address((bank << 32) | (self.rng.randrange(512) << 3), self.rng.randrange(6))

    def offer(self, *, reset=False, fault=None):
        rng = self.rng
        if reset:
            self.reset()
        else:
            for bank in range(self.banks):
                if not self.reads[bank] and not self.wait_read[bank] and rng.randrange(4) == 0:
                    self.reads[bank] = self.address(bank)
                busy = self.writes[bank] or self.write_packets[bank] or self.wait_b[bank]
                if not busy and rng.randrange(4) == 0:
                    self.writes[bank] = self.address(bank)
            if self.visible_read is None and self.read_backlog and rng.randrange(4):
                self.visible_read = self.read_backlog[0]
            if self.pending_b and rng.randrange(4) == 0:
                self.visible_b = True

        if fault == "rlast" and self.visible_read is not None and self.read_backlog:
            self.visible_read = not self.read_backlog[0]
        stray_b = fault == "b" and not self.pending_b and not self.visible_b
        stray_r = fault == "r" and not self.read_backlog and self.visible_read is None
        return Offer(
            reset, tuple(self.reads), rng.randrange(1 << self.banks), tuple(self.writes),
            tuple(beats[0] if beats else None for beats in self.write_packets), rng.randrange(1 << self.banks),
            bool(rng.randrange(3)), bool(rng.randrange(3)), bool(rng.randrange(3)),
            True if stray_r else self.visible_read, self.visible_b or stray_b,
        )

    def observe(self, offer, pins):
        if offer.reset:
            return
        counts = self.metrics
        counts["read_hold"] += pins.read_address is not None and not offer.sink_ar
        counts["write_hold"] += pins.write_address is not None and not offer.sink_aw
        counts["duplex"] += bool(pins.read_pulls and pins.take_read and
                                 (pins.write_beat and offer.sink_w or pins.write_responses))
        for bank in range(self.banks):
            use = 1 << bank
            if self.reads[bank] is not None and pins.read_pushes & use:
                command = self.reads[bank]
                self.read_backlog.extend([False] * command.length + [True])
                self.reads[bank] = None
                self.wait_read[bank] = True
                counts["reads"] += 1
            if pins.read_pulls & use and pins.take_read and self.read_backlog:
                expected_last = self.read_backlog.popleft()
                self.visible_read = None
                if expected_last:
                    self.wait_read[bank] = False
                counts["read_beats"] += 1
            if self.writes[bank] is not None and pins.write_pushes & use:
                command = self.writes[bank]
                for i in range(command.length + 1):
                    self.write_packets[bank].append(
                        WriteBeat(self.rng.getrandbits(64), self.rng.randrange(1, 256), i == command.length),
                    )
                self.writes[bank] = None
                counts["writes"] += 1
            elif self.write_packets[bank] and pins.write_pulls & use and pins.write_beat:
                if self.write_packets[bank].popleft().last:
                    self.pending_b = True
                    self.wait_b[bank] = True
                counts["write_beats"] += 1
            if pins.write_responses & use and pins.take_response:
                self.pending_b = False
                self.visible_b = False
                self.wait_b[bank] = False
                counts["responses"] += 1
