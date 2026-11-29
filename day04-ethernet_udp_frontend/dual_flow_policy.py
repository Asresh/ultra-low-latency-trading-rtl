"""Host-side rule encoding and independent dual-stack ingress policy."""
from __future__ import annotations

from dataclasses import dataclass
from ipaddress import IPv4Address, IPv6Address, ip_network

from net_wire import bit_fields


KEY = bytes.fromhex(
    "6d5a56da255b0ec2416725f9fcf83c376d19143a4f250ed68b1752da9f76a0d4"
    "6f2e4a5cc91bd48b63700c11"
)
OK, RULE_MISS, RULE_DROP = 0, 15, 16


@dataclass(frozen=True)
class Flow:
    source: IPv4Address | IPv6Address
    destination: IPv4Address | IPv6Address
    sport: int
    dport: int
    tags: tuple[int, ...] = ()

    @property
    def v6(self):
        return self.source.version == 6

    @property
    def outer(self):
        return self.tags[0] if self.tags else 0

    @property
    def inner(self):
        return self.tags[1] if len(self.tags) == 2 else 0

    def pins(self):
        return self.v6, int(self.source), int(self.destination), self.sport, self.dport, len(self.tags), self.outer, self.inner

    def rss(self):
        # Python projects the high 32-bit window of a left-shifting key.
        encoded = bit_fields(*zip(self.pins(), (1,128,128,16,16,2,12,12)))
        key = int.from_bytes(KEY,"big")
        result = 0
        for shift in range(315):
            if encoded & (1 << (314-shift)):
                result ^= key >> 320
            key = (key << 1) & ((1 << 352)-1)
        return result


@dataclass(frozen=True)
class Rule:
    source: str
    destination: str
    sport: tuple[int, int] = (0,65535)
    dport: tuple[int, int] = (0,65535)
    tags: tuple[int, ...] | None = None
    group: tuple[int, int] = (0,0)
    drop: bool = False

    @property
    def networks(self):
        return ip_network(self.source, strict=True), ip_network(self.destination, strict=True)

    @property
    def specificity(self):
        source, destination = self.networks
        return destination.prefixlen, source.prefixlen

    def accepts(self, flow):
        source, destination = self.networks
        return (flow.source in source and flow.destination in destination and
                self.sport[0] <= flow.sport <= self.sport[1] and
                self.dport[0] <= flow.dport <= self.dport[1] and
                (self.tags is None or self.tags == flow.tags))

    def valid(self, queues):
        try:
            source, destination = self.networks
        except ValueError:
            return False
        base, bits = self.group
        return (source.version == destination.version and 0 <= bits <= 4 and
                base >= 0 and base % (1 << bits) == 0 and base+(1 << bits) <= queues and
                (self.tags is None or len(self.tags) <= 2 and all(0 <= x < 4096 for x in self.tags)) and
                all(0 <= lo <= hi <= 65535 for lo,hi in (self.sport,self.dport)))

    def pack(self):
        source, destination = self.networks
        base, bits = self.group
        depth = 3 if self.tags is None else len(self.tags)
        outer, inner = ((self.tags or ())+(0,0))[:2]
        sport_low, sport_high = self.sport
        dport_low, dport_high = self.dport
        return bit_fields(
            (base,4),(bits,3),(depth,2),(outer,12),(inner,12),
            (sport_low,16),(sport_high,16),(dport_low,16),(dport_high,16),
            (source.prefixlen,8),(destination.prefixlen,8),
            (int(source.network_address),128),(int(destination.network_address),128),
            (source.version == 6,1),(self.drop,1),(1,1),(0,12),
        )


@dataclass(frozen=True)
class Route:
    reason: int
    hit: bool
    row: int
    queue: int
    rss: int
    epoch: int


class Policy:
    def __init__(self, rows, queues, epoch_bits):
        self.rows, self.queues, self.epoch_bits = rows, queues, epoch_bits
        self.reset()

    def reset(self):
        self.epoch = 0
        self.active = {}
        self.shadow = {}

    def write(self, row, rule):
        if not 0 <= row < self.rows or (rule is not None and not rule.valid(self.queues)):
            return False
        if rule is None:
            self.shadow.pop(row,None)
        else:
            self.shadow[row] = rule
        return True

    def commit(self):
        if self.epoch+1 == 1 << self.epoch_bits:
            return False
        self.active, self.shadow = self.shadow, {}
        self.epoch += 1
        return True

    def lookup(self, flow, validation=OK):
        if validation != OK:
            return Route(validation,False,0,0,0,self.epoch)
        candidates = [(row,rule) for row,rule in self.active.items() if rule.accepts(flow)]
        rss = flow.rss()
        if not candidates:
            return Route(RULE_MISS,False,0,0,rss,self.epoch)
        row, rule = max(candidates, key=lambda item: (*item[1].specificity,-item[0]))
        base, width = rule.group
        queue = base+(rss & ((1 << width)-1))
        return Route(RULE_DROP if rule.drop else OK,True,row,0 if rule.drop else queue,rss,self.epoch)
