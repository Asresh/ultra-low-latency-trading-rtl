"""Check the host trace boundary independently of the native fixture."""
import struct
import unittest

from observation_capture import decode_windows


MAX64 = (1 << 64) - 1


def header(seq=0, tick=0, pre=1, post=0):
    data = struct.pack("!4s4BI2Q2HQ", b"LOB1", 1, 0, 7, 0, 16, seq, tick, pre, post, 4)
    return f"1 0 {data.hex()}"


def record(seq, tick, last, epoch=7, reserved=0):
    data = struct.pack("!2QB3sBHB2Q", seq, tick, epoch, b"\x00\x00\x01", 9, 1234, 3,
                       seq, reserved)
    return f"0 {int(last)} {data.hex()}"


class ObservationCaptureDecoderTest(unittest.TestCase):
    def test_wrap_and_valid_trigger(self):
        window, = decode_windows((header(), record(MAX64, MAX64, False), record(0, 0, True)))
        self.assertEqual(window.trigger_sequence, 0)
        self.assertEqual(window.generation, 16)
        self.assertEqual(tuple(item.sequence for item in window.observations), (MAX64, 0))
        self.assertEqual(window.observations[1].tag, 1234)
        self.assertTrue(window.observations[1].end)

    def test_trigger_tick_and_sequence_are_checked(self):
        for corrupted_header in (header(tick=9), header(seq=5)):
            with self.subTest(corrupted_header=corrupted_header):
                with self.assertRaisesRegex(ValueError, "trigger position or tick"):
                    list(decode_windows((corrupted_header, record(MAX64, MAX64, False), record(0, 0, True))))

    def test_bad_context_is_rejected(self):
        test_cases = (
            ((record(0, 0, True),), "without a header"),
            ((header(), record(0, 0, True)), "TLAST differs"),
            ((header(), record(0, 0, False)), "truncated"),
            ((header(), record(0, 0, False), record(1, 1, True, epoch=8)), "mixed observation epochs"),
            ((header(), record(0, 0, False, reserved=1)), "nonzero reserved"),
            ((header(), record(0, 0, False), record(0, 1, True)), "order is repeated"),
        )
        for records, message in test_cases:
            with self.subTest(message=message):
                with self.assertRaisesRegex(ValueError, message):
                    list(decode_windows(records))


if __name__ == "__main__":
    unittest.main()
