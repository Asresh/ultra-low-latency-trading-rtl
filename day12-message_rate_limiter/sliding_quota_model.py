"""Independent absolute-time reference model for shared and private rolling quotas."""

from collections import deque
from dataclasses import dataclass
from enum import IntEnum


class Admission(IntEnum):
    PASS = 0
    LIMITED = 1
    BAD_KEY = 2
    BAD_COST = 3
    BAD_TICK = 4
    DISABLED = 5
    IMPOSSIBLE = 6


class Configuration(IntEnum):
    UPDATED = 0
    BAD_FIELDS = 1
    STALE = 2
    EXHAUSTED = 3


@dataclass(frozen=True)
class Profile:
    span: int
    limit: int

    def project(self, history, tick, cost):
        """Use a chronological deque to find the first release meeting the deficit."""
        retained = [(when, amount) for when, amount in history if tick - when < self.span]
        usage = sum(amount for _, amount in retained)
        shortage = usage + cost > self.limit
        if not shortage:
            return usage, tick, False
        if cost > self.limit:
            return usage, None, True
        capacity = self.limit - usage
        for when, amount in retained:
            capacity += amount
            if cost <= capacity:
                return usage, when + self.span, True
        raise AssertionError("releasing the complete retained history never met the deficit")


@dataclass(frozen=True)
class RowWrite:
    private: bool
    session: int
    enable: bool
    span: int
    limit: int
    epoch: int


@dataclass(frozen=True)
class Request:
    session: int
    tick: int
    cost: int
    tag: int


@dataclass(frozen=True)
class Receipt:
    status: Admission
    session: int
    tag: int
    tick: int
    epoch: int
    port_used: int = 0
    session_used: int = 0
    blocked: int = 0
    retry: int = None


class Ledger:
    def __init__(self, sessions, span, tick_max, epoch_max):
        self.sessions = sessions
        self.span = span
        self.tick_max = tick_max
        self.epoch_max = epoch_max
        self.reset()

    def reset(self):
        self.epoch = 0
        self.watermark = None
        self.profiles = [None] * (self.sessions + 1)
        self.history = [deque() for _ in self.profiles]

    def configure(self, offer):
        if offer.private:
            valid_scope = 0 <= offer.session < self.sessions
        else:
            valid_scope = offer.session == 0
        valid_profile = (0 < offer.span <= self.span and offer.limit > 0
                         if offer.enable else offer.span == 0 and offer.limit == 0)
        if not valid_scope or not valid_profile:
            return Configuration.BAD_FIELDS, self.epoch
        if offer.epoch != self.epoch:
            return Configuration.STALE, self.epoch
        if self.epoch == self.epoch_max:
            return Configuration.EXHAUSTED, self.epoch
        row = offer.session + 1 if offer.private else 0
        self.profiles[row] = Profile(offer.span, offer.limit) if offer.enable else None
        self.epoch += 1
        return Configuration.UPDATED, self.epoch

    def admit(self, offer):
        def receipt(status, *details):
            return Receipt(status, offer.session, offer.tag, offer.tick, self.epoch, *details)

        if not 0 <= offer.session < self.sessions:
            return receipt(Admission.BAD_KEY)
        if offer.cost <= 0:
            return receipt(Admission.BAD_COST)
        if self.watermark is not None and self.watermark > offer.tick:
            return receipt(Admission.BAD_TICK)
        self.watermark = offer.tick
        row = offer.session + 1
        shared_profile, private_profile = self.profiles[0], self.profiles[row]
        if shared_profile is None or private_profile is None:
            return receipt(Admission.DISABLED)

        shared_used, shared_retry, shared_block = shared_profile.project(
            self.history[0], offer.tick, offer.cost)
        private_used, private_retry, private_block = private_profile.project(
            self.history[row], offer.tick, offer.cost)
        blocked = int(shared_block) + 2 * int(private_block)
        if shared_retry is None or private_retry is None:
            return receipt(Admission.IMPOSSIBLE, shared_used, private_used, blocked)
        retry = max(shared_retry, private_retry)
        if blocked:
            return receipt(Admission.LIMITED, shared_used, private_used, blocked,
                           retry if retry <= self.tick_max else None)

        for scope in (0, row):
            event_history = self.history[scope]
            while event_history and offer.tick - event_history[0][0] >= self.span:
                event_history.popleft()
            event_history.append((offer.tick, offer.cost))
        return receipt(Admission.PASS, shared_used, private_used, 0, offer.tick)
