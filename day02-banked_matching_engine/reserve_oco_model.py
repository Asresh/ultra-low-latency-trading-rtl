"""Independent order-level OCO policy over the native reserve model."""

from dataclasses import replace
from enum import IntEnum

from reserve_model import (
    Command, Geometry, ImportPart, PROFILES, Kind, Operation, Prevention, Reject, ReserveBook, ReserveMatcher, Result,
)


class PairCommand(IntEnum):
    LINK = 0
    REMOVE = 1
    QUERY = 2
    STAGE = 3


class PairResult(IntEnum):
    LINKED = 0
    UNLINKED = 1
    INSPECTED = 2
    TRIGGERED = 3
    STAGED = 4
    CANCELLED = 5


PAIR_TIF = 3
STRICT_PAIR_COUNT = 1
OCO_PROFILES = {**PROFILES, "narrow": Geometry(2, 5, 9, 2, 2, 1, sequence_width=5, owner_width=3)}


def pair_command(g, primary, destination=0, *, bank=0, owner=0, tag=0,
                 action=PairCommand.LINK, cancel=False):
    """Put a peer ID into the concatenated price and three size fields."""
    q = g.quantity_width
    mask = g.max_quantity
    if not 0 <= destination < 1 << (g.price_width+3*q):
        raise ValueError("peer ID is outside the command payload")
    return Command(bank, tag, operation=Operation.MANAGE, tif=PAIR_TIF, stp=action,
                   side=cancel, order_id=primary, owner=owner, price=destination >> (3*q),
                   quantity=(destination >> (2*q)) & mask, display=(destination >> q) & mask,
                   import_visible=destination & mask)


def strict_begin(geometry, command, count):
    encoded = pair_command(geometry, 0, count)
    return replace(command, stp=STRICT_PAIR_COUNT, price=encoded.price, quantity=encoded.quantity,
                   display=encoded.display, import_visible=encoded.import_visible)


def pair_argument(geometry, command):
    q = geometry.quantity_width
    return (((command.price << q | command.quantity) << q | command.display) << q | command.import_visible)


class OcoBook(ReserveBook):
    def __init__(self, geometry):
        super().__init__(geometry)
        self.pairs = {}
        self.staged_pairs = None
        self.expected_pairs = None

    def _unlink(self, key):
        other = self.pairs.pop(key, None)
        if other is not None:
            del self.pairs[other]
        return other

    def _retire(self, key):
        self._unlink(key)
        super()._retire(key)

    def _fok_depth(self, command, makers):
        taken = set()
        available = 0
        for key, row in makers:
            if command.stp == Prevention.CANCEL_MAKER and row.owner == command.owner:
                continue
            if key in taken:
                continue
            available += row.total
            taken.add(self.pairs.get(key, key))
        return available

    def _match_events(self, command, maker, row, remaining):
        peer = self.pairs.get(maker)
        fill = self._match_one(command, maker, row, remaining)
        if peer is None:
            return [fill]
        companion = self.orders[peer]
        self._retire(peer)
        return [
            replace(fill, last=False),
            Result(Kind.OCO, last=fill.last, side=companion.side, maker=peer, price=companion.price,
                   quantity=companion.total, remaining=fill.remaining, total=companion.total,
                   visible=companion.visible, peak=companion.peak, owner=companion.owner,
                   level_count=maker, reason=PairResult.TRIGGERED),
        ]

    def _snapshot(self):
        return [replace(event, refreshed=True, level_total=self.pairs[event.maker])
                if not event.last and event.maker in self.pairs else event
                for event in super()._snapshot()]

    def _restore(self, command):
        begin = command.tif == ImportPart.BEGIN
        goal = pair_argument(self.geometry, command) if begin and command.stp == STRICT_PAIR_COUNT else None
        if (begin and self.staged is None and command.order_id <= self.geometry.slots and
                goal is not None and goal > command.order_id//2):
            return [Result.reject(Reject.IMPORT)]
        if (command.tif == ImportPart.COMMIT and self.staged_pairs is not None and
                self.expected_pairs is not None and len(self.staged_pairs)//2 != self.expected_pairs):
            return [Result.reject(Reject.IMPORT)]
        events = super()._restore(command)
        if events[0].kind == Kind.IMPORT:
            if command.tif == ImportPart.BEGIN:
                self.staged_pairs = {}
                self.expected_pairs = goal
            elif command.tif == ImportPart.COMMIT:
                self.pairs, self.staged_pairs = self.staged_pairs, None
                self.expected_pairs = None
            elif command.tif == ImportPart.ABORT:
                self.staged_pairs = None
                self.expected_pairs = None
        return events

    def _oco(self, command):
        c, g = command, self.geometry
        is_stage = c.stp == PairCommand.STAGE
        if (is_stage != (self.staged is not None) or
            (is_stage and self.expected_pairs is not None and len(self.staged_pairs)//2 == self.expected_pairs)):
            return Result.reject(Reject.IMPORT)
        rows = self.staged if is_stage else self.orders
        pairs = self.staged_pairs if is_stage else self.pairs
        linking = c.stp in (PairCommand.LINK, PairCommand.STAGE)
        removing = c.stp == PairCommand.REMOVE
        arg = pair_argument(g,c)
        key = c.order_id
        wire_peer = arg & ((1 << g.id_width)-1)
        if key >= g.slots or (linking and (wire_peer >= g.slots or wire_peer == key)):
            return Result.reject(Reject.ID)
        if (arg != (wire_peer if linking else 0)) or (c.side and not removing):
            return Result.reject(Reject.POLICY)
        if key not in rows or (linking and wire_peer not in rows):
            return Result.reject(Reject.ABSENT)
        row = rows[key]
        if row.owner != c.owner or (linking and rows[wire_peer].owner != c.owner):
            return Result.reject(Reject.OWNER)
        if (linking and (key in pairs or wire_peer in pairs)) or (removing and key not in pairs):
            return Result.reject(Reject.POLICY)

        peer = wire_peer if linking else pairs.get(key)
        cancelled = removing and c.side
        linked = linking or (not removing and peer is not None)
        qty = visible = reused = 0
        if linking:
            pairs[key], pairs[peer] = peer, key
            code = PairResult.STAGED if is_stage else PairResult.LINKED
        elif cancelled:
            qty, visible, reused = rows[peer].total, rows[peer].visible, row.total
            self._retire(key)
            self._retire(peer)
            code = PairResult.CANCELLED
        elif removing:
            self._unlink(key)
            code = PairResult.UNLINKED
        else:
            code = PairResult.INSPECTED
        return Result(Kind.OCO, side=row.side, maker=key, price=row.price, quantity=reused,
                      total=row.total, visible=row.visible, peak=row.peak, owner=row.owner,
                      refreshed=linked, level_total=qty, level_visible=visible,
                      level_count=peer or 0, reason=code)

    def _invariants(self):
        super()._invariants()
        for rows, pairs in ((self.orders, self.pairs), (self.staged, self.staged_pairs)):
            if rows is None:
                assert pairs is None
                continue
            for key, peer in pairs.items():
                assert key != peer and pairs[peer] == key
                assert rows[key].owner == rows[peer].owner

    def execute(self, command):
        if command.operation == Operation.MANAGE and command.tif == PAIR_TIF:
            result = self._oco(command)
            self._invariants()
            return [result]
        return super().execute(command)


class OcoMatcher(ReserveMatcher):
    book_type = OcoBook
