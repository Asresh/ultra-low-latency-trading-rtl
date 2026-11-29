"""Round-trip and corruption cases for a combined native journal checkpoint."""

from dataclasses import replace
import unittest
from zlib import crc32

from membership_checkpoint import FOOTER, HEADER, MembershipArchive
from membership_model import Snapshot
from replay_checkpoint import Archive
from replay_model import Beat, Geometry, Packet


def example():
    g = Geometry(3,3,2,2,8,4,8)
    frames = tuple(Packet(seq,seq,(Beat(seq,1,True,seq),)) for seq in (17,18,19))
    journal = Archive(g,4,20,frames)
    snapshot = Snapshot(4,5,20,17,0b101,(2,4,5),(15,0,20))
    return MembershipArchive(journal,snapshot,4)


class CheckpointTests(unittest.TestCase):
    def test_roundtrip_preserves_gap_bearing_cursor(self):
        image = example()
        decoded = MembershipArchive.decode(image.encode())
        self.assertEqual(decoded,image)
        plan = decoded.restore(5,7)
        self.assertEqual((plan.epoch,plan.seed),(5,17))
        self.assertEqual([beat.tag for beat in plan.beats],[17,18,19])
        self.assertEqual(plan.change.starts,(15,0,20))
        self.assertEqual((plan.change.version,plan.change.mask,plan.change.tag),(0,5,7))

    def test_inconsistent_archive_boundary(self):
        image=example()
        for change in ({"epoch":3},{"next":21},{"earliest":16}):
            with self.assertRaisesRegex(ValueError,"boundaries"):
                MembershipArchive(image.journal,replace(image.snapshot,**change),4)

    def test_incoherent_ports(self):
        image=example()
        for change in ({"versions":(2,4,6)},{"cursors":(15,1,20)},{"cursors":(15,0,21)},
                       {"versions":(0,4,5)},{"versions":(2,4)}):
            with self.assertRaises(ValueError):
                MembershipArchive(image.journal,replace(image.snapshot,**change),4)

    def test_unknown_or_reused_epoch(self):
        image=example()
        for epoch in (0,4,16):
            with self.assertRaises(ValueError):
                image.restore(epoch)

    def test_outer_corruption_and_truncation(self):
        data=bytearray(example().encode())
        with self.assertRaisesRegex(ValueError,"truncated"):
            MembershipArchive.decode(data[:3])
        data[-FOOTER.size-1] ^= 1
        with self.assertRaisesRegex(ValueError,"CRC"):
            MembershipArchive.decode(data)

    def test_wrapped_journal_crc_is_checked_independently(self):
        data=bytearray(example().encode())
        _,_,size=HEADER.unpack_from(data)
        data[HEADER.size+size-1] ^= 1
        data[-FOOTER.size:]=FOOTER.pack(crc32(data[:-FOOTER.size]))
        with self.assertRaisesRegex(ValueError,"archive CRC"):
            MembershipArchive.decode(data)

    def test_empty_membership_restores_only_window(self):
        image=example()
        unused=replace(image.snapshot,members=0,cursors=(0,0,0))
        self.assertIsNone(MembershipArchive(image.journal,unused,4).restore(5).change)


if __name__=="__main__":
    unittest.main()
