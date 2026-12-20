"""Run from tools with python3 -m unittest test_arm64_encodings."""

import os
import subprocess
import sys
import unittest
from pathlib import Path

TOOL = Path(__file__).resolve().parent / 'arm64_encodings.py'


class TableTest(unittest.TestCase):
    @unittest.skipIf(os.environ.get('KOVA_TEST_ZIG') == 'skip', 'no Zig edit; main runs zig cc integration')
    def test_words_are_what_the_assembler_gives(self):
        run = subprocess.run([sys.executable, '-B', str(TOOL), '--check'], capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, 'rerun tools/arm64_encodings.py: ' + run.stdout + run.stderr)


if __name__ == '__main__':
    unittest.main()
