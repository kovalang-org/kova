"""The limits of incremental/record_cost.py: what fails, and what says that a limit can be lower."""
from pathlib import Path
import sys
import unittest

sys.path[:0] = [str(Path(__file__).parent / 'incremental')]
import record_cost  # noqa: E402


class RecordCost(unittest.TestCase):
    def test_only_a_higher_cost_fails(self):
        for on, fails, lower in ((1100, False, False), (1102, False, False), (1105, True, False), (1097, False, False), (1090, False, True)):
            line, over = record_cost.judge('p', 1000, on, 100)
            self.assertEqual((over, 'FAILED' in line, 'lower the limit' in line), (fails, fails, lower), line)

    def test_a_faster_check_that_records_the_same_passes(self):
        self.assertFalse(record_cost.judge('p', 500, 600, 100)[1])


if __name__ == '__main__':
    unittest.main()
