"""Validate the host reconciler at the sealed-journal boundary."""

from __future__ import annotations

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from portfolio_journal import JournalError, pack_journal
from portfolio_model import Caps
from portfolio_vectors import Campaign, PROFILES
from risk_checkpoint import View, compile_plan, scope_views
from risk_model import Key, Operation, Policy


class CheckpointPlanTest(unittest.TestCase):
    def setUp(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.source = Path(temporary.name) / "checkpoint.jsonl"
        self.profile = PROFILES["wide"]
        p = self.profile
        campaign = Campaign(p, 901)
        key = Key(1, 2, 1)
        campaign.reset()
        campaign.configure(key, Policy(1, 1, p.max_price, p.max_qty, p.max_notional, p.slots))
        campaign.caps(1, Caps(count=2))
        campaign.roll(292)
        campaign.order(Operation.NEW, key, 1, p.max_price, p.max_qty)
        campaign.order(Operation.FILL, key, 1, p.max_price - 3, 19, generation=1, event=1)
        self.views = scope_views(campaign.model)
        with self.source.open("w", encoding="ascii", newline="") as file:
            self.anchor = pack_journal("wide", campaign.stimulus, campaign.gold, file)

    def test_compiles_ordered_wide_views_losslessly(self):
        plan = compile_plan(self.source, self.anchor, 701)
        self.assertEqual(plan["profile"], "wide")
        self.assertEqual(plan["terminal_digest"], self.anchor)
        self.assertEqual(plan["begin"], {"id": 701, "epoch": 292})
        self.assertEqual(plan["journal_rows"], 6)
        self.assertGreater(self.views[1].gross, 2**32)
        self.assertEqual(self.views[1].orders, 1)
        total = 45
        count = 3
        values = self.views[1]
        # Concatenate independent fixed-width binary strings in published order.
        expected = int("".join(
            f"{value:0{width}b}" for value, width in [
                (values.gross, total), (values.turnover, total), (1, count),
                (2, 3), (0, total), (2, count), (0, total),
            ]
        ), 2)
        self.assertEqual(int(plan["rows"][1]["view"], 16), expected)
        self.assertEqual([row["scope"] for row in plan["rows"]], [0, 1, 2, 3])
        self.assertEqual([row["last"] for row in plan["rows"]], [False, False, False, True])

    def test_wrong_anchor_rejected(self):
        with self.assertRaisesRegex(JournalError, "anchor"):
            compile_plan(self.source, "a" * 64, 701)

    def test_prefix_without_last_record_rejected(self):
        lines = self.source.read_text(encoding="ascii").splitlines(keepends=True)
        self.source.write_text("".join(lines[:-1]), encoding="ascii")
        with self.assertRaisesRegex(JournalError, "anchor"):
            compile_plan(self.source, self.anchor, 701)

    def test_corrupted_prefix_rejected(self):
        text = self.source.read_text(encoding="ascii")
        self.source.write_text(text.replace('"order":2', '"order":3', 1), encoding="ascii")
        with self.assertRaisesRegex(JournalError, "digest|order"):
            compile_plan(self.source, self.anchor, 701)

    def test_hardware_transaction_range(self):
        for invalid in (0, -1, 65536, True):
            with self.subTest(invalid=invalid):
                with self.assertRaisesRegex(ValueError, "identity"):
                    compile_plan(self.source, self.anchor, invalid)
        for invalid in (0, 65, True):
            with self.subTest(invalid=invalid):
                with self.assertRaisesRegex(ValueError, "width"):
                    compile_plan(self.source, self.anchor, 3, invalid)

    def test_wire_encoding_rejects_overflow_and_booleans(self):
        for field in (True, -1, 1 << 45):
            with self.subTest(field=field):
                with self.assertRaisesRegex(ValueError, "view value"):
                    View(field, 0, 0, 0, 0, 0, 0).pack(self.profile)


if __name__ == "__main__":
    unittest.main()
