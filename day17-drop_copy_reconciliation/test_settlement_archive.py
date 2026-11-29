"""Verify archive projection against independently sealed native audit scenarios."""

from dataclasses import replace
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from audit_tape import frame, verify
from check_investigator import Scenario, seal
from drop_copy_audit import AuditError, Profile
from drop_copy_model import Key, Payload, Status
from drop_copy_partition_model import Observation, Restart
from settlement_archive import project


class SettlementArchiveTest(unittest.TestCase):
    def setUp(self):
        scratch = TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.path = Path(scratch.name) / "sealed.dca"
        self.profile = Profile(namespaces=2, wait=400, history=256)
        simulation = Scenario(self.profile)
        simulation.step(reset=True)
        basis = Payload(3, 8, 11, 0)
        other = Payload(7, 6, 22, 1)

        def pair(namespace, key, body):
            entry = Observation(namespace, (key, body))
            simulation.send("primary", entry)
            simulation.send("copy", entry)
            simulation.wait_report(Status.MATCH, key)

        pair(0, Key(0, 1, 2, 80), basis)
        simulation.send("restart", Restart(0,2))
        simulation.wait_report(Status.RESTART)
        pair(0, Key(2, 1, 2, 80), basis)
        pair(0, Key(2, 1, 2, 80, 1), basis)
        pair(0, Key(2, 1, 2, 81, 1), other)
        pair(0, Key(2, 1, 2, 81), other)
        pair(1, Key(0, 1, 2, 80), other)
        seal(simulation)
        self.path.write_bytes(b"".join(frame(row.encode(self.profile), self.profile)
                                       for row in simulation.model.journal))
        _, self.anchor = verify(self.path, self.profile)

    def test_exact_replay_allows_cross_epoch_bust_without_duplicate_exposure(self):
        state = project(self.path, self.anchor, 6, include_rows=True)
        left, right = state["namespaces"]
        self.assertEqual((left["position"], left["cash_debit"], left["open_fills"]), (0,0,0))
        self.assertEqual(left["outcomes"], {
            "BUST": 1, "DUPLICATE": 1, "FILL": 1, "NEW_EPOCH": 1,
            "STAGED_BUST": 1, "SUPPRESSED_FILL": 1,
        })
        self.assertEqual([row["state"] for row in left["executions"]], ["closed", "closed"])
        self.assertEqual((right["position"], right["cash_debit"], right["open_fills"]), (-6,-132,1))
        self.assertEqual(state["capacity_or_integrity_exceptions"], 0)
        self.assertEqual(state["sha256"], self.anchor.sha256)

    def test_capacity_is_namespace_local_and_lost_evidence_is_counted(self):
        state = project(self.path, self.anchor, 2, evidence_limit=1)
        left, right = state["namespaces"]
        self.assertEqual(left["outcomes"]["FULL"], 2)
        self.assertEqual(right["open_fills"], 1)
        self.assertEqual(state["capacity_or_integrity_exceptions"], 2)
        self.assertEqual(state["exceptions_omitted"], 1)
        self.assertEqual(state["exceptions"][0]["key"]["execution"], 81)

    def test_invalid_anchor_or_truncated_capture_cannot_return_projection(self):
        wrong = replace(self.anchor, sha256="0"*64)
        with self.assertRaisesRegex(AuditError, "independent terminal seal"):
            project(self.path, wrong, 6)
        self.path.write_bytes(self.path.read_bytes()[:-4])
        with self.assertRaisesRegex(AuditError, "truncated"):
            project(self.path, self.anchor, 6)

    def test_small_geometry_and_negative_evidence_limit_reject(self):
        for slots, evidence_limit in ((1, 3), (6, -1)):
            with self.assertRaisesRegex(AuditError, "one namespace|per namespace"):
                project(self.path, self.anchor, slots, evidence_limit=evidence_limit)


if __name__ == "__main__":
    unittest.main()
