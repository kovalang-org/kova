"""Run from tools with python3 -m unittest test_arm64_encodings."""

import subprocess
import sys
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import arm64_encodings as enc

TOOL = Path(__file__).resolve().parent / 'arm64_encodings.py'


class TableTest(unittest.TestCase):
    def test_words_are_what_the_assembler_gives(self):
        run = subprocess.run([sys.executable, '-B', str(TOOL), '--check'], capture_output=True, text=True)
        self.assertEqual(run.returncode, 0, 'rerun tools/arm64_encodings.py: ' + run.stdout + run.stderr)

    def test_bad_displacement_in_kova_fails_even_if_the_zig_table_matches(self):
        with TemporaryDirectory() as tmp:
            source = Path(tmp) / enc.SOURCE.name
            source.write_text(enc.SOURCE.read_text().replace('0x14000002, "b .+8"', '0x14000001, "b .+8"'))
            with patch.object(enc, 'SOURCE', source), redirect_stdout(StringIO()) as output:
                self.assertEqual(enc.main(['--check']), 1)
            self.assertIn('b .+8: expected 0x14000001, assembler 0x14000002', output.getvalue())


if __name__ == '__main__':
    unittest.main()
