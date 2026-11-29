"""Check independent snapshot wire parsing and exact restore validation."""

from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from position_basis_model import Basis, Command, GEOMETRIES, Ledger, FILL, OPEN, SEAL
from position_checkpoint import Checkpoint, read, save


class PositionCheckpointTests(unittest.TestCase):
    def setUp(self):
        self.g = GEOMETRIES["main"]
        ledger = Ledger(self.g)
        for command in (
            Command(OPEN, 1, 1, 8, 1),
            Command(FILL, 1, 1, 8, 2, price=9, qty=3),
            Command(FILL, 1, 1, 9, 3, price=10, qty=1),
            Command(FILL, 1, 1, 10, 4, price=7, qty=1, sell=True),
        ):
            ledger.result(command)
        self.state = ledger.books[1].state
        self.receipt = ledger.result(Command(SEAL, 1, 1, 11, 5))[0]

    def test_roundtrip_and_restore(self):
        record = Checkpoint.from_reply(self.g, self.receipt)
        self.assertEqual(record.basis, self.state)
        self.assertEqual(record.basis.residue, 1)
        with TemporaryDirectory() as folder:
            path = Path(folder) / "account.json"
            save(path, record)
            self.assertEqual(record, read(path))
            request = read(path).restore(epoch=3, sequence=52, tag=4)
        self.assertEqual(request["s_seed"], hex(self.state.wire(self.g)))
        self.assertEqual(request["s_book"], 1)
        self.assertEqual(request["s_epoch"], 3)

    def test_partial_corruption(self):
        record = Checkpoint.from_reply(self.g, self.receipt)
        with TemporaryDirectory() as folder:
            path = Path(folder) / "account.json"
            save(path, record)
            path.write_text(path.read_text().replace('"epoch":1', '"epoch":2'))
            with self.assertRaisesRegex(ValueError, "checksum"):
                read(path)
        with self.assertRaisesRegex(ValueError, "net P&L"):
            Checkpoint.from_reply(self.g, self.receipt ^ 1)

    def test_impossible_basis_and_stale_epoch(self):
        prior = Checkpoint.from_reply(self.g, self.receipt)
        row = prior.payload()
        row["state"] = hex(Basis(short=True).wire(self.g))
        with self.assertRaisesRegex(ValueError, "invariant"):
            Checkpoint.from_payload(row)
        with self.assertRaisesRegex(ValueError, "epoch"):
            prior.restore(epoch=1, sequence=52, tag=4)


if __name__ == "__main__":
    unittest.main()
