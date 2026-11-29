"""OCO archive guards around companion scope, ownership and on-wire framing."""

from dataclasses import replace
import unittest

from oco_checkpoint import OcoCheckpoint
from reserve_checkpoint import BadCheckpoint, Captured, Checkpoint, ImageOrder
from reserve_model import Geometry, ImportPart, Kind, Operation, Result
from reserve_oco_model import PairCommand


class OcoArchiveTests(unittest.TestCase):
    def setUp(self):
        self.geometry = Geometry(2, 3, 4, 2, 1, 1)
        original = ImageOrder(2, 1, 1, 3, 1, 1, 3)
        peer = ImageOrder(0, 1, 2, 2, 2, 0, 3)
        self.base = Checkpoint(self.geometry, 1, (original,peer))
        self.snapshot = Captured(self.base, 5, 2, 9, 10, (
            Result(Kind.SNAPSHOT, maker=2, refreshed=True, level_total=0),
            Result(Kind.SNAPSHOT, maker=0, refreshed=True, level_total=2),
        ))

    def test_native_round_trip(self):
        image = OcoCheckpoint.from_capture(self.snapshot)
        self.assertEqual(image.pairs, ((0,2),))
        self.assertEqual(image, OcoCheckpoint.from_bytes(image.to_bytes()))
        restore = list(image.restore(65534,bank=0,capture_after=True))
        self.assertEqual([item.tag for item in restore], [65534,65535,0,1,2,3])
        self.assertEqual((restore[0].stp,restore[0].import_visible),(1,1))
        self.assertEqual(restore[3].operation, Operation.MANAGE)
        self.assertEqual(restore[3].stp, PairCommand.STAGE)
        self.assertEqual(restore[3].import_visible, 2)
        self.assertEqual(restore[4].tif, ImportPart.COMMIT)

    def test_nonreciprocal_and_padding(self):
        left,right = self.snapshot.extensions
        with self.assertRaisesRegex(BadCheckpoint, "reciprocal"):
            OcoCheckpoint.from_capture(replace(self.snapshot, extensions=(left,replace(right,refreshed=False,level_total=0))))
        with self.assertRaisesRegex(BadCheckpoint, "padding"):
            OcoCheckpoint.from_capture(replace(self.snapshot, extensions=(replace(left,quantity=1),right)))

    def test_owner_and_checksum(self):
        left,right = self.base.orders
        with self.assertRaisesRegex(BadCheckpoint, "ownership"):
            OcoCheckpoint(replace(self.base,orders=(left,replace(right,owner=1))), ((0,2),))
        raw = bytearray(OcoCheckpoint.from_capture(self.snapshot).to_bytes())
        raw[-6] ^= 1
        with self.assertRaisesRegex(BadCheckpoint, "checksum"):
            OcoCheckpoint.from_bytes(raw)


if __name__ == "__main__":
    unittest.main()
