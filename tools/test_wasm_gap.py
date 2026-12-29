"""Exercise the gzip limit without building a module or fetching Binaryen."""
import contextlib
import io
import unittest
from unittest.mock import patch

import wasm_gap


class Gap(unittest.TestCase):
    @patch.dict(wasm_gap.GAPS, sieve=(6900, 14.00))
    def test_smaller_gap_cannot_hide_growth(self):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertTrue(wasm_gap.report('sieve', (15000, 6969, 6000), (13000, 6300, 5500)))
            self.assertFalse(wasm_gap.report('sieve', (15000, 6970, 6000), (13000, 6300, 5500)))
        self.assertIn('6900', output.getvalue())
        self.assertIn('--only sieve', output.getvalue())

    @patch.dict(wasm_gap.GAPS, sieve=(100000, 13.68))
    def test_compare_before_rounding(self):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertTrue(wasm_gap.report('sieve', (1, 100000, 1), (1, 85820, 1)))
            self.assertFalse(wasm_gap.report('sieve', (1, 100000, 1), (1, 85819, 1)))
        self.assertIn('--only sieve', output.getvalue())

    @patch.dict(wasm_gap.GAPS, sieve=(6643, 14.00))
    def test_smaller_gap_suggests_the_edit_and_passes(self):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertTrue(wasm_gap.report('sieve', (14029, 6643, 5548), (11422, 5734, 4852)))
        self.assertIn("lower GAPS['sieve'][1] in tools/wasm_gap.py from 14.00 to 13.68", output.getvalue())
