"""Check provisional image replay, canonical framing, and corruption detection."""

from dataclasses import replace
import unittest

from market_handover_image import DELTA, HEADER, OK, ROW, Frame, Geometry, HandoverConsumer, Identity
from market_handover_restore import commands
from market_reference import Command, Config, Operation, Order


class HandoverImageTests(unittest.TestCase):
    def setUp(self):
        self.g = Geometry(Config(banks=2, levels=5, slots=3, quantity_width=4, sequence_width=3),3,8,3)
        self.identity = Identity(7,0,0x51,2,3)
        self.header = Frame(HEADER,OK,self.identity,sequence=7)
        self.rows = self.g.rows({0:Order(False,1,5)})
        event = Command(0,Operation.REPLACE,7,order_id=0,new_id=2,price=4,quantity=3)
        self.delta = self.g.delta(event,event.sequence)
        self.cut = self.g.rows({2:Order(False,4,3)})
        self.done = Frame.terminal(self.identity,self.g,self.rows,OK,0,(self.delta,),self.cut)

    def through_base(self):
        reader=HandoverConsumer(self.g)
        self.assertIsNone(reader.accept(self.header))
        for idx,row in enumerate(self.rows):
            self.assertIsNone(reader.accept(Frame(ROW,OK,self.identity,index=idx,row=row)))
        return reader

    def test_replay_and_modular_native_anchor(self):
        reader=self.through_base()
        self.assertIsNone(reader.accept(Frame(DELTA,OK,self.identity,delta=self.delta)))
        verified=reader.accept(self.done)
        self.assertEqual(verified.final,self.cut)
        tape=list(commands(self.g,verified,1))
        self.assertEqual([cmd.sequence for cmd in tape],[4,5,6,7])
        self.assertEqual([cmd.instrument for cmd in tape],[1]*4)
        self.assertEqual(tape[-1].new_id,2)

    def test_reject_a_cut_even_when_corrupt_delta_crc_is_fresh(self):
        reader=self.through_base()
        bad=self.delta^1
        reader.accept(Frame(DELTA,OK,self.identity,delta=bad))
        forged=Frame.terminal(self.identity,self.g,self.rows,OK,0,(bad,),self.cut)
        with self.assertRaisesRegex(ValueError,"checksum"):
            reader.accept(forged)

    def test_exact_identity_and_record_padding(self):
        reader=HandoverConsumer(self.g)
        reader.accept(self.header)
        with self.assertRaisesRegex(ValueError,"identity"):
            reader.accept(Frame(ROW,OK,self.identity._replace(run=0x52),row=self.rows[0]))
        with self.assertRaisesRegex(ValueError,"position"):
            reader.accept(Frame(ROW,OK,self.identity,row=self.rows[0],count=1))
        with self.assertRaisesRegex(ValueError,"status"):
            reader.accept(replace(self.done,status=15))


if __name__=="__main__":
    unittest.main()
