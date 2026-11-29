"""Independent OUCH order and manifest scoreboard for real SoupBinTCP retry traffic."""

from dataclasses import dataclass, replace
import argparse
from pathlib import Path

from gen_ouch_vectors import Act, DEFAULT_LOGIN, SESSION, Scenario
from ouch_checkpoint import Archive, Metadata, order_to_word, row_fields
from ouch_model import Command, CommandKind, SessionState, COMMAND_WIDTHS, pack
from ouch_protocol import Status, VenueEvent, login_accepted, unframe
from ouch_recovery_manifest import Op, Outcome, Receipt, REPLY_WIDTHS, Request, from_evidence, inspect_archive


MANIFEST_EXCHANGE = 22
MANIFEST_VIEW = 23
STALLED_RETRY_RACE = 24


@dataclass
class Staging:
    id: int
    context: tuple
    needed: int
    members: dict


class ManifestOracle:
    def __init__(self, native):
        self.native = native
        self.reset()

    def reset(self):
        self.epoch, self.highwater = 0, 0
        self.stage = None
        self.published = None
        self.attempted = set()

    def link(self, up, previous):
        if up and not previous:
            self.epoch += 1
        if not up:
            self.stage = None
            self.published = None
            self.attempted.clear()

    def context(self):
        session = self.native
        if session.up and session.state == SessionState.ACTIVE and not session.replaying and not session.close_socket:
            return self.epoch, session.session, session.checkpoint
        return None

    def fingerprint(self, slot):
        order = self.native.store.view(slot)
        return row_fields(order_to_word(order))[1] if order.outstanding else None

    def apply(self, req):
        stage = self.stage
        accepted = len(stage.members) if stage else 0
        status = Outcome.OK
        if req.op == Op.BEGIN:
            context = req.socket_epoch, req.session_id, req.next_sequence
            if stage:
                status = Outcome.STATE
            elif req.id <= self.highwater:
                status = Outcome.ID
            elif self.context() != context:
                status = Outcome.CONTEXT
            elif req.count > self.native.store.capacity:
                status = Outcome.COUNT
            else:
                self.stage = Staging(req.id, context, req.count, {})
        elif not stage:
            status = Outcome.STATE
        elif req.id != stage.id:
            status = Outcome.ID
        elif req.op == Op.ABORT:
            self.stage = None
            accepted = 0
        elif self.context() != stage.context:
            status = Outcome.CONTEXT
        elif req.op == Op.COMMIT:
            if stage.needed != accepted:
                status = Outcome.COUNT
            else:
                self.highwater = stage.id
                self.stage = None
                self.published = stage
        elif not 0 <= req.slot < self.native.store.capacity or self.fingerprint(req.slot) != req.command:
            status = Outcome.ENTRY
        elif req.slot in stage.members:
            status = Outcome.DUPLICATE
        elif stage.needed == accepted:
            status = Outcome.COUNT
        else:
            stage.members[req.slot] = req.command
            accepted += 1
        return Receipt(req.op, status, req.id, req.slot, accepted)

    def policy(self, slot):
        if not 0 <= slot < self.native.store.capacity:
            return Status.OK
        if not self.published or slot not in self.published.members:
            return Status.RECOVERY_REQUIRED
        if self.context() != self.published.context or self.fingerprint(slot) != self.published.members[slot]:
            return Status.RECOVERY_STALE
        if slot in self.attempted:
            return Status.RECOVERY_SPENT
        return Status.OK

    def view(self):
        state = bool(self.published and self.context() == self.published.context)
        mask = sum(1 << slot for slot in self.attempted)
        return pack((self.epoch, 0, state, self.highwater, mask), (32, 1, 1, 64, self.native.store.capacity))


class Fixture(Scenario):
    def __init__(self, slots):
        super().__init__(slots, replay_depth=5)
        self.manifest = ManifestOracle(self.device)
        self.receipts = []
        self.archive = None

    def reset(self):
        super().reset()
        self.manifest.reset()

    def link(self, up):
        self.manifest.link(up, self.device.up)
        super().link(up)

    def exchange(self, request, outcome=Outcome.OK, hold=0):
        receipt = self.manifest.apply(request)
        if receipt.status != outcome:
            raise AssertionError(f"manifest response {receipt.status.name} expected {outcome.name}")
        self.receipts.append(receipt)
        self._action(MANIFEST_EXCHANGE, hold, payload=request.bits() << sum(REPLY_WIDTHS) | receipt.bits())

    def view(self):
        self._action(MANIFEST_VIEW, payload=self.manifest.view())

    def begin(self, identifier, count, *, epoch=None, outcome=Outcome.OK):
        epoch = self.manifest.epoch if epoch is None else epoch
        request = Request(Op.BEGIN, identifier, epoch, SESSION, self.device.checkpoint, count)
        self.exchange(request, outcome)

    def row(self, identifier, slot, *, outcome=Outcome.OK, flip=False):
        fingerprint = self.manifest.fingerprint(slot)
        self.exchange(Request(Op.ROW, identifier, slot=slot, command=fingerprint ^ flip), outcome, hold=4)

    def retry_expectation(self, command, status):
        notice, frame = self.device.command(command, retry_policy=self.manifest.policy(command.slot))
        self._check(notice, status)
        self._tx(frame)
        if frame:
            self.manifest.attempted.add(command.slot)

    def retry(self, slot, ref, status, *, barrier=True):
        command = Command(CommandKind.RETRY, slot, next(self.next_tag), ref)
        self._action(Act.COMMAND, payload=command.pack())
        self.retry_expectation(command, status)
        if barrier:
            self.barrier(slot)

    def race(self, slot, ref):
        event = VenueEvent("S", next(self.clock), reason=ord("S")).frame()
        command = Command(CommandKind.RETRY, slot, next(self.next_tag), ref)
        payload = int.from_bytes(event,"little") << sum(COMMAND_WIDTHS) | command.pack()
        self._action(STALLED_RETRY_RACE, len(event), 4, payload)
        self._check(self.device.frame(unframe(event)), Status.OK)
        self.history.append(event)
        self.retry_expectation(command, Status.RECOVERY_STALE)

    def host_manifest(self, identifier):
        session = self.device
        self.archive = Archive(
            29, Metadata(False, session.killed, session.market, session.store.high_water,
                         session.checkpoint, session.session),
            tuple(order_to_word(session.store.view(slot)) for slot in range(session.store.capacity)),
        ).encode()
        evidence, entries = inspect_archive(self.archive)
        evidence.update(manifest_id=identifier, socket_epoch=self.manifest.epoch)
        evidence["decisions"] = [
            {**entry.evidence_fields(), "disposition": "approved", "evidence": f"venue-lab:{entry.slot}"}
            for entry in entries
        ]
        plan = from_evidence(self.archive, evidence)
        first = len(self.receipts)
        for req in plan.requests():
            self.exchange(req, hold=3)
        plan.verify_receipts(self.receipts[first:])
        return evidence


def scenario(slots):
    s = Fixture(slots)
    last = slots - 1
    s.up()
    order_ref = s.enter(0, qty=19)
    cancel_ref = s.enter(last, qty=31)
    s.ack(last)
    s.cmd(CommandKind.CANCEL, last, ref=cancel_ref, expected=Status.OK)
    s.barrier(0)
    s.retry(0, order_ref, Status.RECOVERY_REQUIRED)
    previous_history = tuple(s.history)
    s.reconnect(begin=1, ack=1)
    s.begin(11, 2, outcome=Outcome.CONTEXT)
    s.rx(*previous_history, max_keep=4, remember=False)

    s.begin(11, 2)
    s.row(11, 0, flip=True, outcome=Outcome.ENTRY)
    s.row(11, 0)
    s.row(11, 0, outcome=Outcome.DUPLICATE)
    s.exchange(Request(Op.COMMIT, 11), Outcome.COUNT)
    s.retry(0, order_ref, Status.RECOVERY_REQUIRED)
    s.row(11, last)
    s.exchange(Request(Op.COMMIT, 11), hold=9)
    s.view()
    s.retry(0, order_ref+20, Status.STALE_REFERENCE)
    s.hold_tx_after(0)
    s.retry(0, order_ref, Status.OK, barrier=False)
    s.race(last, cancel_ref)
    s.hold_tx_after(-1)
    s.barrier(last)
    s.view()
    evidence = s.host_manifest(12)
    s.retry(0, order_ref, Status.RECOVERY_SPENT)
    s.retry(last, cancel_ref, Status.OK)
    s.view()
    s.begin(12, 2, outcome=Outcome.ID)

    s.reconnect()
    s.begin(17, 2, epoch=2, outcome=Outcome.CONTEXT)
    s.retry(0, order_ref, Status.RECOVERY_REQUIRED)
    s.begin(17, 1)
    s.row(17, 0)
    s.ack(0)
    s.exchange(Request(Op.COMMIT, 17), Outcome.CONTEXT)
    s.exchange(Request(Op.ABORT, 17), hold=3)
    s.view()
    s.retry(last, cancel_ref, Status.RECOVERY_REQUIRED)
    return s, evidence


def main():
    import json

    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--slots", type=int, default=8)
    args = parser.parse_args()
    if not 2 <= args.slots <= 255:
        parser.error("manifest fixture needs 2 through 255 slots")
    fixture, evidence = scenario(args.slots)
    fixture.write(args.output)
    (args.output / "reconciled.ocp").write_bytes(fixture.archive)
    (args.output / "evidence.json").write_text(json.dumps(evidence, indent=2) + "\n")
    print(f"certified vectors: {len(fixture.receipts)} admin replies, "
          f"{len(fixture.packets)} exact native frames, {len(fixture.notices)} notices")


if __name__ == "__main__":
    main()
