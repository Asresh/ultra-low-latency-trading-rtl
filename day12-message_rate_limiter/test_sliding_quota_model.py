"""Boundary examples for the absolute-time rolling quota oracle."""

import unittest

from sliding_quota_model import Admission, Configuration, Ledger, Profile, Request, RowWrite


class RollingQuotaTest(unittest.TestCase):
    def test_releases_multiple_costs_on_the_same_tick(self):
        ledger = Profile(6, 8)
        history = [(14, 3), (14, 2), (15, 3)]
        self.assertEqual(ledger.project(history, 18, 5), (8, 20, True))
        self.assertEqual(ledger.project(history, 20, 5), (3, 20, False))

    def test_later_of_two_independent_capacity_releases(self):
        ledger = Ledger(3, 8, 255, 31)
        self.configure(ledger, False, 0, 8, 7)
        self.configure(ledger, True, 0, 3, 4)
        self.configure(ledger, True, 1, 8, 7)
        self.assertEqual(ledger.admit(Request(0, 10, 3, 1)).status, Admission.PASS)
        self.assertEqual(ledger.admit(Request(1, 11, 3, 2)).status, Admission.PASS)
        denied = ledger.admit(Request(0, 12, 2, 3))
        self.assertEqual((denied.port_used, denied.session_used, denied.blocked, denied.retry),
                         (6, 3, 3, 18))
        self.assertEqual(ledger.admit(Request(0, 17, 2, 4)).status, Admission.LIMITED)
        self.assertEqual(ledger.admit(Request(0, 18, 2, 5)).status, Admission.PASS)

    def test_reconfigure_preserves_costs_outside_earlier_narrow_window(self):
        ledger = Ledger(2, 8, 255, 31)
        self.configure(ledger, False, 0, 8, 10)
        self.configure(ledger, True, 0, 1, 4)
        self.assertEqual(ledger.admit(Request(0, 9, 3, 1)).status, Admission.PASS)
        self.assertEqual(ledger.admit(Request(0, 10, 3, 2)).status, Admission.PASS)
        self.configure(ledger, True, 0, 0, 0)
        self.assertEqual(ledger.admit(Request(0, 11, 1, 3)).status, Admission.DISABLED)
        self.configure(ledger, True, 0, 4, 4)
        result = ledger.admit(Request(0, 11, 2, 4))
        self.assertEqual((result.status, result.session_used, result.retry),
                         (Admission.LIMITED, 6, 14))
        self.assertEqual(ledger.admit(Request(0, 10, 1, 5)).status, Admission.BAD_TICK)

    def test_retry_does_not_wrap_past_last_representable_tick(self):
        ledger = Ledger(1, 4, 15, 31)
        self.configure(ledger, False, 0, 3, 3)
        self.configure(ledger, True, 0, 3, 3)
        accepted = ledger.admit(Request(0, 14, 3, 1))
        denied = ledger.admit(Request(0, 15, 1, 2))
        self.assertEqual((accepted.status, accepted.retry), (Admission.PASS, 14))
        self.assertEqual((denied.status, denied.retry), (Admission.LIMITED, None))
        reversed_time = ledger.admit(Request(0, 0, 1, 3))
        self.assertEqual(reversed_time.status, Admission.BAD_TICK)

    def test_stale_or_exhausted_update_leaves_previous_profile_in_effect(self):
        ledger = Ledger(1, 4, 15, 2)
        self.configure(ledger, False, 0, 4, 5)
        self.configure(ledger, True, 0, 2, 2)
        status, _ = ledger.configure(RowWrite(True, 0, True, 4, 4, 1))
        self.assertEqual(status, Configuration.STALE)
        status, epoch = ledger.configure(RowWrite(True, 0, False, 0, 0, ledger.epoch))
        self.assertEqual((status, epoch), (Configuration.EXHAUSTED, 2))
        self.assertEqual(ledger.admit(Request(0, 0, 3, 1)).status, Admission.IMPOSSIBLE)

    def configure(self, ledger, private, key, span, limit):
        status, _ = ledger.configure(RowWrite(private, key, bool(span), span, limit, ledger.epoch))
        self.assertEqual(status, Configuration.UPDATED)


if __name__ == "__main__":
    unittest.main()
