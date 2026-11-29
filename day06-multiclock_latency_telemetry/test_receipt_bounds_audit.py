"""Exercise exact conversion across reference-rate changes and capture faults."""
from dataclasses import replace
import unittest

from latency_units import RateEpoch, RateMap
from receipt_bounds_audit import Bracket, signed65
from receipt_bounds_vectors import Endpoint, Match


class ReceiptBoundsAudit(unittest.TestCase):
    def setUp(self):
        start=Endpoint(1,False,2,0x78,0,10)
        stop=Endpoint(1,True,2,0x78,1,12)
        self.record=Bracket(1,2,3,22,3,15,20,-3,10,Match(start,stop,21).bits())

    def test_integrate_each_endpoint_across_rate_changes(self):
        clock=RateMap((RateEpoch(0,2,0),RateEpoch(14,5,0)))
        row=self.record.render(clock)
        self.assertEqual((row["lower_ticks"],row["upper_ticks"]),(-3,10))
        self.assertEqual((row["lower_q32"],row["upper_q32"]),(-9<<32,38<<32))
        self.assertEqual(row["disposition"],"unresolved")

    def test_signed_65_bit_boundary(self):
        self.assertEqual(signed65((1<<65)-3), -3)
        self.assertEqual(signed65((1<<64)-1), (1<<64)-1)
        with self.assertRaises(ValueError):
            signed65(1<<65)

    def test_corrupt_lower_and_disposition_are_rejected(self):
        with self.assertRaisesRegex(ValueError,"contradict endpoint"):
            replace(self.record,low=-2).render()
        with self.assertRaisesRegex(ValueError,"contradicts recorded"):
            replace(self.record,disposition=0).render()
        with self.assertRaisesRegex(ValueError,"unqualified receipt"):
            replace(self.record,found=2).render()

    def test_missing_witness_never_has_nanosecond_bounds(self):
        empty=replace(self.record,disposition=3,found=2,start_receipt=0,low=0,high=0)
        row=empty.render(RateMap((RateEpoch(0,2,0),)))
        self.assertIsNone(row["start_receipt"])
        self.assertIsNone(row["lower_q32"])
        self.assertIsNone(row["upper_ticks"])


if __name__=="__main__":
    unittest.main()
