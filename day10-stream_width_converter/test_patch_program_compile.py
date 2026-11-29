"""Host compiler tests for sparse allocation and safe near-boundary edits."""

import unittest

from patch_program_compile import Target, compile_edit
from patch_program_vectors import BAD_FCS, PRECONDITION, evaluate
from fcs_vectors import trailer
from splice_vectors import input_words


class CompileTests(unittest.TestCase):
    def test_sparse_pack_and_preview(self):
        target=Target(32,4,2,False)
        edit=compile_edit({
            "wire_length":9,
            "trim_head":1,
            "prefix":"58",
            "expect":[{"offset":0,"bytes":"62"},{"offset":3,"bytes":"65"},{"offset":7,"bytes":"69"}],
            "replace":[{"offset":1,"bytes":"43"},{"offset":7,"bytes":"49"}],
        },target)
        self.assertEqual(edit.patches[0].checks,0b1001)
        self.assertEqual(edit.patches[0].writes,0b0010)
        self.assertEqual(edit.patches[1].offset,7)
        _,output=evaluate(edit,list(input_words(b"abcdefghi",4,2)),4,32,4,False)
        self.assertEqual(output,b"XbCdefghI")

    def test_conflict_and_bounds(self):
        for extra in [
            {"replace":[{"offset":1,"bytes":"aabb"},{"offset":2,"bytes":"bb"}]},
            {"expect":[{"offset":1,"bytes":"aa"},{"offset":1,"bytes":"bb"}]},
            {"expect":[{"offset":10,"bytes":"bb"}]},
            {"expect":[{"offset":0,"bytes":""}]},
            {"trim_head":11},
        ]:
            with self.subTest(extra=extra), self.assertRaises(ValueError):
                compile_edit({"wire_length":10,**extra},Target(32,4,2,False))

    def test_identical_read_preconditions_merge(self):
        edit=compile_edit({"wire_length":6,"expect":[{"offset":1,"bytes":"aabb"},{"offset":2,"bytes":"bb"}]},
                          Target(32,4,1,False))
        self.assertEqual(edit.patches[0].expected,0xbbaa)
        self.assertEqual(edit.patches[0].checks,3)

    def test_operation_count_is_a_hard_limit(self):
        with self.assertRaisesRegex(ValueError,"operation count"):
            compile_edit({"wire_length":6,"expect":[{"offset":0,"bytes":"aabb"},{"offset":5,"bytes":"bb"}]},
                         Target(32,4,1,False))

    def test_fcs_precedes_a_wrong_comparison(self):
        body=b"ABCDE"
        wire=body+trailer(body,True)
        edit=compile_edit({"wire_length":len(wire),"crc_mode":"castagnoli",
                           "expect":[{"offset":0,"bytes":"ff"}]},
                          Target(32,4,2,True))
        report,_=evaluate(edit,list(input_words(wire,3,1)),3,32,4,True)
        self.assertEqual(report[-1],PRECONDITION)
        report,_=evaluate(edit,list(input_words(wire[:-1]+bytes([wire[-1]^1]),3,1)),3,32,4,True)
        self.assertEqual(report[-1],BAD_FCS)

    def test_native_length_limit_includes_a_fresh_fcs(self):
        with self.assertRaisesRegex(ValueError,"edited wire length"):
            compile_edit({"wire_length":65535,"append_crc":True},Target(65535,4,2,False))


if __name__=="__main__":
    unittest.main()
