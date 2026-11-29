from copy import deepcopy
from dataclasses import replace
import json
import unittest

from gen_manifest_vectors import scenario
from ouch_checkpoint import Archive
from ouch_recovery_manifest import Op, Outcome, Receipt, from_evidence, inspect_archive, unique_json


class EvidenceValidation(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        fixture, cls.evidence = scenario(4)
        cls.archive = fixture.archive

    def test_valid_certificates_have_pending_enter_and_canonical_cancel_words(self):
        manifest = from_evidence(self.archive, self.evidence)
        self.assertEqual([entry.pending_kind for entry in manifest.approved], [1, 3])
        self.assertEqual([entry.order_ref for entry in manifest.approved], [1, 2])
        requests = list(manifest.requests())
        self.assertEqual([request.op for request in requests], [Op.BEGIN, Op.ROW, Op.ROW, Op.COMMIT])
        self.assertEqual([request.slot for request in requests if request.op == Op.ROW], [0, 3])

    def test_venue_observed_and_unresolved_records_never_get_permissions(self):
        modified = deepcopy(self.evidence)
        modified["decisions"][0]["disposition"] = "observed"
        modified["decisions"][1]["disposition"] = "unresolved"
        manifest = from_evidence(self.archive, modified)
        self.assertEqual(manifest.approved, ())
        self.assertEqual([request.op for request in manifest.requests()], [Op.BEGIN, Op.COMMIT])

    def test_denied_and_allowed_records_may_be_submitted_in_any_order(self):
        modified = deepcopy(self.evidence)
        modified["decisions"].reverse()
        modified["decisions"][1]["disposition"] = "observed"
        manifest = from_evidence(self.archive, modified)
        self.assertEqual([entry.slot for entry in manifest.approved], [3])

    def test_wrong_checkpoint_id_payload_hash_watermark_and_session_fail(self):
        for key, wrong in (("archive_sha256", "λ"), ("archive_id", 1), ("next_sequence", 1),
                           ("session_id", "DEMO     "), ("format", None)):
            with self.subTest(key=key), self.assertRaisesRegex(ValueError,key):
                from_evidence(self.archive, {**self.evidence, key: wrong})

    def test_advance_or_replace_archive_on_same_session_requires_a_fresh_verdict(self):
        archive = Archive.decode(self.archive)
        updated = replace(
            archive, metadata=replace(archive.metadata, checkpoint=archive.metadata.checkpoint + 1),
        ).encode()
        with self.assertRaisesRegex(ValueError,"checkpoint"):
            from_evidence(updated, self.evidence)

    def test_empty_and_out_of_range_manifest_or_socket_tokens_fail(self):
        cases = (("manifest_id", 0), ("manifest_id", True), ("socket_epoch", -1), ("socket_epoch", 1 << 32))
        for key, wrong in cases:
            with self.subTest(key=key), self.assertRaises(ValueError):
                from_evidence(self.archive, {**self.evidence, key: wrong})

    def test_no_silent_absence_on_incomplete_or_duplicate_pending_review(self):
        source = self.evidence["decisions"]
        for rows in ([], source[:1], [source[0], source[0]], [source[0], {**source[1], "slot": 1}]):
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                from_evidence(self.archive, {**self.evidence, "decisions": rows})

    def test_retry_authority_requires_upstream_verdict_and_full_pending_identity(self):
        for key, wrong in (("evidence", "  "), ("disposition", "transport_cut"), ("order_ref", 50),
                           ("command_sha256", "00"*32), ("kind", 2)):
            modified = deepcopy(self.evidence)
            modified["decisions"][0][key] = wrong
            with self.subTest(key=key), self.assertRaises(ValueError):
                from_evidence(self.archive, modified)

    def test_corrupt_images_never_produce_membership(self):
        payload = bytearray(self.archive)
        payload[-2] ^= 4
        with self.assertRaises(ValueError):
            inspect_archive(payload)

    def test_duplicate_object_fields_fail_during_json_load(self):
        raw = '{"decisions": [{"slot": 1, "disposition": "observed", "disposition": "approved"}]}'
        with self.assertRaisesRegex(ValueError,"duplicate JSON field"):
            json.loads(raw, object_pairs_hook=unique_json)


class ReceiptVerification(unittest.TestCase):
    def test_all_held_replies_must_echo_op_identifier_slot_and_count(self):
        fixture, evidence = scenario(2)
        manifest = from_evidence(fixture.archive, evidence)
        expected = (
            Receipt(Op.BEGIN, Outcome.OK, manifest.id, 0, 0),
            Receipt(Op.ROW, Outcome.OK, manifest.id, 0, 1),
            Receipt(Op.ROW, Outcome.OK, manifest.id, 1, 2),
            Receipt(Op.COMMIT, Outcome.OK, manifest.id, 0, 2),
        )
        manifest.verify_receipts(expected)
        for variant in (expected[:-1], (*expected[:-1], replace(expected[-1], status=Outcome.CONTEXT)),
                        (*expected[:-1], replace(expected[-1], id=manifest.id+1)),
                        (*expected[:-2], replace(expected[-2], slot=0), expected[-1])):
            with self.subTest(replies=variant), self.assertRaises(ValueError):
                manifest.verify_receipts(variant)


if __name__ == "__main__":
    unittest.main()
