"""Drive checkpoint transactions against a real portfolio gateway and journal."""

from __future__ import annotations

import argparse
from dataclasses import astuple, replace
from enum import IntEnum
from pathlib import Path
from random import Random

from portfolio_journal import pack_journal
from portfolio_model import Caps, Control, ControlOp, PortfolioModel
from portfolio_vectors import Campaign, PROFILES
from risk_checkpoint import View, compile_plan, scope_views
from risk_model import Key, Operation, Policy, Request, Status, encode_reply


class Command(IntEnum):
    RESET = 0
    CONFIG = 1
    ORDER = 2
    AUDIT = 3
    CONTROL = 4
    CONTROL_REPLY = 5
    BEGIN = 6
    ROW = 7
    REPORT = 8
    DONE = 9
    FAULT = 10
    VERIFY_WAITING = 11
    WAITING_ORDER = 12
    RESUME_ORDER = 13


class Verdict(IntEnum):
    MATCH = 0
    STALE_ID = 1
    MALFORMED = 2
    UNBALANCED_CHECKPOINT = 3
    NATIVE_FAILURE = 4
    WRONG_EPOCH = 5
    DIFFERENCE = 6
    UNBALANCED_LEDGER = 7


class Scenario:
    def __init__(self, name: str, seed: int):
        self.name = name
        self.profile = PROFILES[name]
        self.book = PortfolioModel(self.profile)
        self.rng = Random(seed)
        self.vectors = []
        self.ticket = 0
        self.tag = 0
        self.foreign = 0

    def step(self, cmd: Command, *data: int):
        self.vectors.append(f"{int(cmd)} " + " ".join(f"{v:x}" for v in (*data, *([0] * (11-len(data))))))

    def reset(self):
        self.book.reset()
        self.ticket = 0
        self.foreign = 0
        self.step(Command.RESET)

    def configure(self, key: Key):
        p = self.profile
        policy = Policy(1, 1, p.max_price, p.max_qty, p.max_notional, p.slots)
        self.book.write_native_policy(key, policy)
        self.step(Command.CONFIG, *key, *astuple(policy))

    def order(self, operation: Operation, key: Key, slot: int, price=0, qty=0, generation=0, event=0,
              *, stalled=False, blocked=False):
        self.tag += 1
        req = Request(operation, self.tag, *key, slot, generation, event, price, qty)
        self.step(Command.WAITING_ORDER if blocked else Command.ORDER, *astuple(req))
        if blocked:
            return req
        receipt = self.book.transact(req)
        if not stalled:
            self.audit(receipt)
        return receipt

    def audit(self, receipt):
        self.step(Command.AUDIT, encode_reply(self.profile, receipt.decision), receipt.reason,
                  *astuple(receipt.account), *astuple(receipt.firm), receipt.epoch)

    def control(self, command: Control, *, stalled=False):
        self.step(Command.CONTROL, *astuple(command))
        receipt = self.book.control(command)
        if not stalled:
            self.control_reply(receipt)
        return receipt

    def control_reply(self, receipt):
        view = View.from_book(receipt.exposure, receipt.caps)
        self.step(Command.CONTROL_REPLY, receipt.status, receipt.epoch, view.pack(self.profile))

    def begin(self, epoch=None, *, ticket=None):
        if ticket is None:
            self.ticket += 1
            ticket = self.ticket
        self.step(Command.BEGIN, ticket, self.book.epoch if epoch is None else epoch)
        return ticket

    def row(self, ticket, scope, last, view):
        self.step(Command.ROW, ticket, scope, int(last), view.pack(self.profile))
        if ticket != self.ticket:
            self.foreign += 1

    def stage(self, expected, epoch=None, *, orphan=False):
        ticket = self.begin(epoch)
        if orphan:
            self.row(ticket-1, 0, False, expected[0])
        for scope, view in enumerate(expected):
            self.row(ticket, scope, scope == self.profile.accounts, view)
        return ticket

    def done(self, ticket, verdict, wanted, first=0, fields=0, compared=0, differences=0, *, live, stall=0):
        self.step(Command.DONE, ticket, verdict, wanted, first, fields, compared, differences,
                  int(live), stall, self.foreign)

    def report(self, ticket, wanted_epoch, expected, *, fault=0, bad_scope=0, minimum_stall=0):
        actual = scope_views(self.book)
        errors = [0] * len(actual)
        reading_epoch = [self.book.epoch] * len(actual)
        if fault == 1:
            errors[bad_scope] = 3
        elif fault == 2:
            reading_epoch[bad_scope] ^= 1
        elif fault == 3:
            actual[bad_scope] = replace(actual[bad_scope], gross=actual[bad_scope].gross ^ 1)
        self.step(Command.FAULT, fault, bad_scope)
        combined = 0
        differences = 0
        for scope, (want, seen) in enumerate(zip(expected, actual)):
            compared = tuple(v != w for v, w in zip(astuple(want), astuple(seen)))
            field_mask = sum(different << bit for bit, different in enumerate(compared))
            field_mask |= (reading_epoch[scope] != wanted_epoch) << 7
            combined |= field_mask
            differences += bool(field_mask or errors[scope])
            self.step(Command.REPORT, ticket, scope, errors[scope], reading_epoch[scope],
                      want.pack(self.profile), seen.pack(self.profile), field_mask,
                      minimum_stall + self.rng.randrange(4))
        tally = tuple(sum(astuple(v)[i] for v in actual[:-1]) for i in range(3))
        if any(errors):
            verdict = Verdict.NATIVE_FAILURE
        elif any(value != wanted_epoch for value in reading_epoch):
            verdict = Verdict.WRONG_EPOCH
        elif astuple(actual[-1])[:3] != tally:
            verdict = Verdict.UNBALANCED_LEDGER
        elif differences:
            verdict = Verdict.DIFFERENCE
        else:
            verdict = Verdict.MATCH
        self.done(ticket, verdict, wanted_epoch, reading_epoch[0], combined, len(actual),
                  differences, live=False, stall=minimum_stall + self.rng.randrange(5))
        self.step(Command.FAULT, 0, 0)

    def directed(self, journal_path: Path):
        self.reset()
        key = Key(0, 0, 0)
        self.configure(key)
        # Seal a real journal prefix with the existing independent replay
        # checker and compile its transaction metadata and exact row words.
        campaign = Campaign(self.profile, seed=37)
        campaign.reset()
        p = self.profile
        campaign.configure(key, Policy(1, 1, p.max_price, p.max_qty, p.max_notional, p.slots))
        account_cap = Caps(gross=1000, count=p.slots, usage=1800)
        firm_cap = Caps(usage=2000)
        for acct, cap in ((0, account_cap), (None, firm_cap)):
            self.control(Control(ControlOp.SET, int(acct is None), acct or 0, *cap.wire_fields()))
            campaign.caps(acct, cap)
        self.control(Control(ControlOp.ROLL, 1, epoch=29))
        campaign.roll(29)
        assert self.order(Operation.NEW, key, 0, 10, 10).decision.code == Status.OK
        campaign.order(Operation.NEW, key, 0, 10, 10)
        old_fill = self.order(Operation.FILL, key, 0, 13, 3, 1, 1, stalled=True)
        assert old_fill.decision.code == Status.OK
        campaign.order(Operation.FILL, key, 0, 13, 3, 1, 1)
        old_read = self.order(Operation.SNAPSHOT, key, 0, stalled=True)
        campaign.order(Operation.SNAPSHOT, key, 0)
        with journal_path.open("w", encoding="ascii", newline="") as sink:
            anchor = pack_journal(self.name, campaign.stimulus, campaign.gold, sink)
        plan = compile_plan(journal_path, anchor, 1)
        assert plan["begin"] == {"id": 1, "epoch": 29}
        wants = scope_views(self.book)
        ticket = self.begin()
        for row, view in zip(plan["rows"], wants):
            assert int(row["view"], 16) == view.pack(p)
            self.row(row["id"], row["scope"], row["last"], view)
        pending_amend = self.order(Operation.AMEND, key, 0, 10, 5, 1, 2, blocked=True)
        self.step(Command.VERIFY_WAITING, 7)
        self.audit(old_fill)
        self.step(Command.VERIFY_WAITING, 16)
        self.audit(old_read)
        self.report(ticket, 29, wants, minimum_stall=5)
        self.step(Command.RESUME_ORDER)
        self.audit(self.book.transact(pending_amend))

        # A held regular reply remains attributable to the original writer
        # even as the checkpoint has already fenced the other channels.
        blocked_ctl = self.control(Control(ControlOp.ROLL, 1, epoch=30), stalled=True)
        wants = scope_views(self.book)
        ticket = self.stage(wants, orphan=True)
        self.step(Command.VERIFY_WAITING, 9)
        self.control_reply(blocked_ctl)
        self.report(ticket, 30, wants)

        ticket = self.begin(ticket=0)
        self.done(ticket, Verdict.STALE_ID, 30, live=True, stall=2)
        ticket = self.begin(ticket=self.ticket)
        self.done(ticket, Verdict.STALE_ID, 30, live=True)
        ticket = self.begin()
        self.row(ticket, 0, True, wants[0])
        self.done(ticket, Verdict.MALFORMED, 30, live=True, stall=3)
        ticket = self.begin()
        self.row(ticket, 0, False, replace(wants[0], mask=0, usage_limit=1))
        self.done(ticket, Verdict.MALFORMED, 30, live=True)
        impossible = [*wants[:-1], replace(wants[-1], gross=wants[-1].gross+1)]
        ticket = self.stage(impossible)
        self.done(ticket, Verdict.UNBALANCED_CHECKPOINT, 30, live=True)
        for fault, epoch in [(1, 30), (2, 30), (3, 30), (0, 29)]:
            ticket = self.stage(wants, epoch)
            self.report(ticket, epoch, wants, fault=fault, bad_scope=self.profile.accounts)
        changed = [replace(wants[0], count_limit=0), *wants[1:]]
        ticket = self.stage(changed)
        self.report(ticket, 30, changed)

    def randomize(self, trials):
        p = self.profile
        second = Key(p.accounts-1, p.instruments-1, 0)
        if second != Key(0, 0, 0):
            self.configure(second)
            self.order(Operation.NEW, second, p.slots-1, p.max_price // 2, min(p.max_qty, 785))
        for i in range(trials):
            if i % 13 == 0:
                self.control(Control(ControlOp.ROLL, 1, epoch=self.book.epoch + 1))
            if i % 6 == 0:
                account = self.rng.randrange(p.accounts)
                cap = Caps(gross=self.rng.choice((None, 250, p.max_notional)),
                           count=self.rng.choice((None, 0, p.slots)))
                self.control(Control(ControlOp.SET, 0, account, *cap.wire_fields()))
            current = scope_views(self.book)
            expected = list(current)
            selector = self.rng.randrange(8)
            target = self.rng.randrange(len(expected))
            epoch = self.book.epoch
            if selector == 4:
                expected[target] = replace(expected[target], mask=4, gross_limit=0, count_limit=0,
                                           usage_limit=self.rng.randrange(p.max_notional))
            elif selector == 5:
                expected[-1] = replace(expected[-1], turnover=expected[-1].turnover+1)
            elif selector == 6:
                epoch -= 1
            elif selector == 7:
                ticket = self.begin()
                self.row(ticket, 1, False, expected[0])
                self.done(ticket, Verdict.MALFORMED, self.book.epoch, live=True,
                          stall=self.rng.randrange(6))
                continue
            ticket = self.stage(expected, epoch, orphan=(i % 9 == 0))
            if selector == 5:
                self.done(ticket, Verdict.UNBALANCED_CHECKPOINT, epoch, live=True)
            else:
                fault = selector if 1 <= selector <= 3 else 0
                self.report(ticket, epoch, expected, fault=fault, bad_scope=target)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    parser.add_argument("--profile", choices=sorted(PROFILES), default="narrow")
    parser.add_argument("--trials", type=int, default=100)
    parser.add_argument("--seed", type=int, default=7003)
    args = parser.parse_args()
    args.directory.mkdir(parents=True, exist_ok=True)
    scenario = Scenario(args.profile, args.seed)
    scenario.directed(args.directory / "checkpoint.jsonl")
    scenario.randomize(args.trials)
    (args.directory / "vectors.txt").write_text("\n".join(scenario.vectors) + "\n", encoding="ascii")


if __name__ == "__main__":
    main()
