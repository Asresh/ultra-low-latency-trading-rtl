"""Validate DCS1 geometry, padding, checksums and lifecycle labels."""

from dataclasses import replace
import unittest
import zlib

from drop_copy_audit import AuditError
from settlement_checkpoint_image import HEADER, Image, example


class CheckpointImageTest(unittest.TestCase):
    def test_roundtrip_reconstructs_only_live_inventory(self):
        record=example()
        clone=Image.decode(record.encode())
        self.assertEqual(clone,record)
        left,right=clone.balances()
        self.assertEqual((left["epoch"],left["position"],left["cash_debit"],left["open"]),(2,4,28,1))
        self.assertEqual([row["state"] for row in left["rows"]],["LIVE","BUST_FIRST"])
        self.assertEqual((right["epoch"],right["position"],right["cash_debit"],right["open"]),(0,-3,-51,1))

    def test_crc_and_torn_body_reject(self):
        encoded=bytearray(example().encode())
        encoded[-16]^=0x4
        with self.assertRaisesRegex(AuditError,"CRC"):
            Image.decode(encoded)
        with self.assertRaisesRegex(AuditError,"body size"):
            Image.decode(encoded[:-2])

    def test_valid_crc_cannot_hide_duplicate_identity(self):
        original=example()
        words=list(original.words)
        words[4]=words[2]
        raw=b"".join(word.to_bytes(19,"little") for word in words)
        rebuilt=HEADER.pack(b"DCS1",1,0,2,4,4,len(words),zlib.crc32(raw))+raw
        with self.assertRaisesRegex(AuditError,"duplicate"):
            Image.decode(rebuilt)

    def test_invalid_padding_and_free_rows_reject(self):
        original=example()
        for index,value in ((0,1<<16),(5,8),(5,1<<147)):
            words=list(original.words)
            words[index]=value
            with self.assertRaises(AuditError):
                replace(original,words=tuple(words))


if __name__=="__main__":
    unittest.main()
