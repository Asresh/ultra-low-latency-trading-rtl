"""Exercise coherent archive framing and revision-bound restore plans."""

from dataclasses import replace
import unittest
from zlib import crc32

from cohort_checkpoint import BANK, ORDER, HEADER, BankImage, Cohort, with_seal
from reserve_checkpoint import BadCheckpoint, ImageOrder
from reserve_model import Geometry


class CohortFormatTest(unittest.TestCase):
    def setUp(self):
        self.g=Geometry(3,8,4,8,2,2,5,4,12)
        self.image=Cohort(self.g,13,(
            BankImage(0,4096,(
                ImageOrder(2,0,3,17,2,5,2),
                ImageOrder(0,0,3,13,8,8,1),
            )),
            BankImage(2,7,()),
        ))

    def test_binary_round_trip_and_exact_native_checksum(self):
        raw=self.image.to_bytes()
        self.assertEqual(Cohort.from_bytes(raw),self.image)
        wire=self.image.records()
        packed=b"".join(record.bytes(self.g,13) for record in wire[:-1])
        self.assertEqual(wire[-1].checksum,crc32(packed))
        self.assertEqual([(r.kind,r.bank,r.index) for r in wire[:-1]],
                         [(BANK,0,2),(ORDER,0,0),(ORDER,0,1),(BANK,2,0)])

    def test_corruption_truncation_and_wrong_version(self):
        raw=self.image.to_bytes()
        for position in (HEADER.size,5,len(raw)-5):
            altered=raw[:position]+bytes([raw[position]^1])+raw[position+1:]
            with self.assertRaises(BadCheckpoint):
                Cohort.from_bytes(altered)
        for wrong in (raw[:-1],raw+b"\0",raw[:HEADER.size-1]):
            with self.assertRaises(BadCheckpoint):
                Cohort.from_bytes(wrong)

    def test_checksum_does_not_override_record_shape(self):
        body=list(self.image.records()[:-1])
        body[2]=replace(body[2],index=0)
        with self.assertRaisesRegex(BadCheckpoint,"rank sequence"):
            Cohort.from_records(self.g,13,with_seal(self.g,13,body))
        body=list(self.image.records()[:-1])
        body[-1]=replace(body[-1],bank=0)
        with self.assertRaisesRegex(BadCheckpoint,"once in increasing order"):
            Cohort.from_records(self.g,13,with_seal(self.g,13,body))

    def test_duplicate_crossed_and_noncanonical_images(self):
        first=self.image.banks[0]
        for rows in ((first.rows[0],first.rows[0]),
                     (first.rows[0],replace(first.rows[1],side=1,price=2)),
                     (replace(first.rows[0],visible=0),)):
            with self.assertRaises(BadCheckpoint):
                Cohort(self.g,13,(replace(first,rows=rows),))

    def test_restore_requires_exact_destination_revision_set(self):
        result=self.image.restore_plan(31,{0:19,2:34})
        self.assertEqual(result["start"],{"restore":1,"identity":31,"mask":5,
                                         "expected_revisions":hex(19|(34<<(2*13)))})
        self.assertEqual(result["decision"],{"identity":31,"publish":1})
        for invalid in ({0:19},{0:19,1:34,2:40},{0:19,2:8191}):
            with self.assertRaises(BadCheckpoint):
                self.image.restore_plan(31,invalid)


if __name__=="__main__":
    unittest.main()
