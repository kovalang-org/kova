"""release/speed.py: what stops a release."""
from pathlib import Path
import sys
import unittest

sys.path[:0] = [str(Path(__file__).parent / 'release')]
import speed  # noqa: E402


class ReleaseSpeed(unittest.TestCase):
    def test_over_one_percent_and_a_refused_program_stop_it(self):
        for now, last, stops in ((1009, 1000, False), (900, 1000, False), (1011, 1000, True), (None, 1000, True), (1000, None, True)):
            self.assertEqual(speed.judge('p', now, last)[1], stops, (now, last))


if __name__ == '__main__':
    unittest.main()
