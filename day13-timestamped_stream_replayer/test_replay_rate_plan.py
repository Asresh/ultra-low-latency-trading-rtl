"""Exercise exact inverse timing and serialization in the host planner."""
import random
import unittest

from replay_program import Beat, ReplayError, Tape, U64
from replay_rate_plan import Rate, plan
from replay_rational_vectors import APPEND, START, Replay, Request


class RatePlanTest(unittest.TestCase):
    def test_exact_rate_encodings(self):
        self.assertEqual(Rate.parse("5/3"), Rate(1, 2, 3))
        self.assertEqual(Rate.parse("0.125"), Rate(0, 1, 8))
        self.assertEqual(Rate.parse("1"), Rate(1, 0, 1))
        for text in ("0", "3/0", "65536", "1/65537", "-1", "bad"):
            with self.subTest(text=text), self.assertRaises(ReplayError):
                Rate.parse(text)

    def test_wrap_and_accelerated_same_tick(self):
        tape = Tape((Beat(0, 1, 1, True, 9), Beat(3, 2, 1, True, 10),
                     Beat(3, 3, 1, True, 11)))
        one, two, three = plan(tape, Rate.parse("5/2"), U64-2)
        self.assertEqual(one.wall_offered, U64-1)
        self.assertEqual((two.wall_offered, two.wall_transferred), (0, 1))
        self.assertEqual((two.native_offered, two.source_tick_quantization), (5, 2))
        self.assertEqual((three.wall_offered, three.serialized_edges), (1, 1))

    def test_inverse_plan_agrees_with_independent_advancing_edge_simulation(self):
        rng = random.Random(13120)
        for _ in range(50):
            rate = Rate.parse(rng.choice(("1/7", "2/3", "4/3", "1", "13/7", "65535")))
            ticks = sorted(rng.randrange(20) for _ in range(rng.randrange(1, 7)))
            tape = Tape(tuple(Beat(tick, n, 1, True, n) for n,tick in enumerate(ticks)))
            model = Replay(len(ticks))
            for beat in tape.events:
                model.step(0, Request(APPEND, beat.tick, beat.data, beat.keep, beat.last, beat.tag))
            start, repeats, gap = U64-rng.randrange(100), rng.randrange(1, 4), rng.randrange(15)
            model.step(start, Request(START, repeats=repeats, gap=gap,
                                     rate=(rate.integer, rate.fraction, rate.denominator)))
            transfers = []
            for delta in range(1, 2000):
                wall = (start+delta) & U64
                if model.held:
                    old = model.held
                    transfers.append((old.pass_id, old.beat.tag, old.due, old.tick, old.wall, wall))
                model.step(wall, ready=True)
                if not model.active:
                    break
            expected = [(b.pass_id, b.tag, b.native_due, b.native_offered, b.wall_offered,
                         b.wall_transferred) for b in plan(tape, rate, start, repeats, gap)]
            self.assertEqual(transfers, expected)

    def test_empty_or_invalid_repeats(self):
        with self.assertRaisesRegex(ReplayError, "nonempty"):
            list(plan(Tape(()), Rate.parse("1")))
        tape = Tape((Beat(0, 1, 1, True, 1),))
        with self.assertRaisesRegex(ReplayError, "repeat"):
            list(plan(tape, Rate.parse("1"), repeats=0))


if __name__ == "__main__":
    unittest.main()
