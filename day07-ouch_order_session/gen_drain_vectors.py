"""Generate native byte and lifecycle scoreboards for automatic session drain."""

import argparse
from enum import IntEnum
from pathlib import Path

from gen_ouch_vectors import Act, Scenario
from ouch_model import Command, CommandKind, pack
from ouch_protocol import Status


class DrainAct(IntEnum):
    START = 17
    RESULT = 18
    WAIT_IO = 19
    STALLED_LOGOUT = 20
    STALLED_CANCEL = 21


class DrainStatus(IntEnum):
    DONE = 0
    UNAVAILABLE = 1
    LINK_LOST = 2
    TIMEOUT = 3
    CLOSE_UNCONFIRMED = 4


class DrainFixture(Scenario):
    def __init__(self, slots):
        super().__init__(slots, replay_depth=5)
        self.drain_tag = None
        self.sent = 0

    def barrier(self, slot=0):
        if self.drain_tag is None:
            super().barrier(slot)
        else:
            self.wait_io()

    def wait_io(self, extra_clocks=0):
        self._action(DrainAct.WAIT_IO, len(self.packets), len(self.notices), extra_clocks)

    def start(self, tag, deadline=0):
        if self.drain_tag is not None:
            raise ValueError("fixture already owns a drain")
        self.drain_tag = tag
        self.sent = 0
        self._action(DrainAct.START, deadline, payload=tag)

    def expect_cancel(self, slot):
        order = self.device.store.view(slot)
        cmd = Command(CommandKind.CANCEL, slot, self.drain_tag, order.ref)
        notice, frame = self.device.command(cmd)
        self._check(notice, Status.OK)
        self._tx(frame)
        self.sent += 1
        if frame != b"\0\x0aUX" + order.ref.to_bytes(4, "big") + bytes(4):
            raise AssertionError("automatic block does not request a native full cancellation")
        self.wait_io()

    def logout_frame(self):
        frame = self.device.logout()
        if frame != b"\0\x01O":
            raise AssertionError("automatic drain must send native Soup logout")
        self._tx(frame)

    def report(self, status, live, pending, hold=10):
        body = pack((status, self.drain_tag, self.sent, live, pending, self.device.checkpoint),
                    (3, 16, 8, 8, 8, 64))
        self._action(DrainAct.RESULT, hold, payload=body)
        self.drain_tag = None


def worked(slots):
    fixture = DrainFixture(slots)
    fixture.up()
    fixture.enter(0, qty=17)
    fixture.ack(0)
    fixture.enter(slots-1, qty=29)
    fixture.barrier()
    fixture.start(0x401)
    fixture.expect_cancel(0)
    fixture.status(0, "P")  # Pending is not clearance.
    fixture.ack(slots-1)
    fixture.expect_cancel(slots-1)
    fixture.exec(0, 17, 125_001)  # A fill races with the outstanding cancellation.
    fixture.hold_tx_after(0)
    fixture.event_cancel(slots-1, 29)
    fixture._action(DrainAct.STALLED_LOGOUT)
    fixture.logout_frame()
    fixture.hold_tx_after(-1)
    fixture.report(DrainStatus.DONE, 0, 0)
    fixture.barrier()
    return fixture


def negative_cases(fixture):
    fixture.up()
    fixture.enter(0, qty=19)
    fixture.ack(0)
    fixture.start(0x402, deadline=3)
    fixture.expect_cancel(0)
    fixture.status(0, "I")
    fixture.wait_io(extra_clocks=40)
    fixture._action(Act.TICK, 5)  # The drain bench disables native heartbeat/timeout.
    fixture.report(DrainStatus.TIMEOUT, 1, 0)
    fixture.barrier()
    # On a new operator attempt the prior rejection does not poison the slot.
    fixture.start(0x403, deadline=10)
    fixture.expect_cancel(0)
    fixture.link(False)
    fixture.report(DrainStatus.LINK_LOST, 1, 1)
    fixture.barrier()
    fixture.start(0x404)
    fixture.report(DrainStatus.UNAVAILABLE, 1, 1)

    fixture.up()
    fixture.hold_tx_after(0)
    fixture.start(0x405, deadline=2)
    fixture._action(DrainAct.STALLED_LOGOUT)
    fixture._action(Act.TICK, 4)
    fixture.report(DrainStatus.CLOSE_UNCONFIRMED, 0, 0)
    fixture.start(0x406)
    fixture.report(DrainStatus.UNAVAILABLE, 0, 0)
    fixture.logout_frame()
    fixture.hold_tx_after(-1)
    fixture.barrier()

    fixture.up()
    fixture.enter(0, qty=23)
    fixture.ack(0)
    fixture.hold_tx_after(0)
    fixture.enter(fixture.device.store.capacity - 1, qty=7)
    fixture.start(0x407, deadline=2)
    fixture._action(Act.TICK, 4)
    fixture._action(DrainAct.STALLED_CANCEL)
    fixture.hold_tx_after(-1)
    fixture.expect_cancel(0)
    fixture.report(DrainStatus.TIMEOUT, 1, 2)
    fixture.barrier()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    parser.add_argument("--slots", type=int, default=8)
    parser.add_argument("--worked-only", action="store_true")
    args = parser.parse_args()
    if not 2 <= args.slots <= 255:
        parser.error("--slots must be from 2 through 255")
    fixture = worked(args.slots)
    if not args.worked_only:
        negative_cases(fixture)
    fixture.write(args.output)
    print(f"drain vector checks: {len(fixture.packets)} wire frames, {len(fixture.notices)} notices")


if __name__ == "__main__":
    main()
