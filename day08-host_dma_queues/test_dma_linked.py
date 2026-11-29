"""Host ABI and preflight checks used independently of RTL pin fixtures."""
from dataclasses import replace
import struct
import unittest

from dma_linked import Link, LinkedOpcode, make_descriptor, plan
from dma_protocol import Completion, Descriptor, Region, Status


class LinkedPlanTest(unittest.TestCase):
    def setUp(self):
        self.aperture = Region(0x100, 0x1000)
        self.descriptor = make_descriptor(LinkedOpcode.GATHER, 13, 0x100, 0x123456,
                                          2, tag=0xFA, cookie=0x9BEA)
        self.nodes = {
            0x100: Link(0x200, 0x120, 8, 0x123456, 0),
            0x200: Link(0, 0x220, 5, 0x123456, 1),
        }
        self.reads = []

    def fetch(self, address):
        self.reads.append(address)
        return self.nodes[address].encode() if address in self.nodes else None

    def test_native_descriptor_and_completion_sizes(self):
        raw = self.descriptor.encode()
        self.assertEqual(len(raw), 32)
        self.assertEqual(raw[-4:], b"\x02\x56\x34\x12")
        self.assertEqual(Descriptor.decode(raw), self.descriptor)
        for disposition in (Status.CHAIN_STALE, Status.CHAIN_ERROR):
            result = Completion.of_descriptor(self.descriptor, 1, disposition, 91)
            self.assertEqual(len(result.encode()), 32)
            self.assertEqual(Completion.decode(result.encode()), result)

    def test_adjacent_ranges_and_node_bits(self):
        self.assertEqual(struct.unpack("<QQIIII",self.nodes[0x100].encode()),
                         (0x200,0x120,8,0x123456,0,0))
        audit = plan(self.descriptor,self.aperture,self.fetch)
        self.assertEqual(audit.status,Status.OK)
        self.assertEqual(audit.fetched,(0x100,0x200))
        self.assertEqual(tuple((part.address,part.length) for part in audit.payload),
                         ((0x120,8),(0x220,5)))

    def test_candidate_pointer_into_saved_payload_is_never_fetched(self):
        self.nodes[0x100] = replace(self.nodes[0x100],following=0x120)
        audit = plan(self.descriptor,self.aperture,self.fetch)
        self.assertEqual(audit.status,Status.CHAIN_ERROR)
        self.assertEqual(self.reads,[0x100])
        self.assertFalse(audit.payload)

    def test_second_job_cannot_reuse_prior_generation(self):
        self.nodes[0x200] = replace(self.nodes[0x200],generation=0x123455)
        audit = plan(self.descriptor,self.aperture,self.fetch)
        self.assertEqual(audit.status,Status.CHAIN_STALE)
        self.assertEqual(self.reads,[0x100,0x200])
        self.assertFalse(audit.payload)


if __name__ == "__main__":
    unittest.main()
