"""The limits of incremental/record_cost.py: what fails, and what says that a limit can be lower."""
from pathlib import Path
import sys
import unittest

sys.path[:0] = [str(Path(__file__).parent / 'incremental')]
import record_cost  # noqa: E402


class RecordCost(unittest.TestCase):
    def test_linear_and_quadratic_growth(self):
        for exponent, fails in ((1, False), (2, True)):
            line, over = record_cost.judge_growth('control', 1000 ** exponent, 8000 ** exponent)
            self.assertEqual((over, 'FAILED' in line), (fails, fails), line)

    def test_only_a_higher_cost_fails(self):
        for on, fails, lower in ((1100, False, False), (1102, False, False), (1105, True, False), (1097, False, False), (1090, False, True)):
            line, over = record_cost.judge('p', 1000, on, 100)
            self.assertEqual((over, 'FAILED' in line, 'lower the limit' in line), (fails, fails, lower), line)

    def test_a_small_cost_must_clear_the_next_lower_limit_before_recommending_a_cut(self):
        for cost, lower in ((7.6, False), (6.9, False), (6.4, True)):
            line, _ = record_cost.judge('p', 313, 313 + cost, 8)
            self.assertEqual('lower the limit' in line, lower, line)

    def test_a_faster_check_that_records_the_same_passes(self):
        self.assertFalse(record_cost.judge('p', 500, 600, 100)[1])

    def test_a_slower_check_fails_by_a_fixed_number(self):
        for cost, fails, lower in ((1029, False, False), (1031, True, False), (971, False, False), (960, False, True)):
            line, over = record_cost.judge_check('p', cost, 1000)
            self.assertEqual((over, 'FAILED, a check of a correct program got slower' in line, 'lower the limit' in line),
                             (fails, fails, lower), line)


if __name__ == '__main__':
    unittest.main()
