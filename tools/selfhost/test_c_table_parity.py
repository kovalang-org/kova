"""Negative controls for the independent C table vectors."""
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import c_table_parity as parity


class TableParity(unittest.TestCase):
    def test_table_receipt_profile_and_target_are_all_significant(self):
        receipt = bytes.fromhex((parity.VECTORS / 'missing.receipt.hex').read_text())
        profile = receipt[:71] + bytes(5)
        text = (parity.VECTORS / 'target-check.txt').read_bytes()
        target = 'linux-x86_64'
        wire = parity.vector(parity.FIXTURE, 'c', profile)
        missing = parity.vector(parity.FIXTURE, 'missing', profile)
        self.assertEqual(len(wire), 6564)
        self.assertEqual(len(missing), 289)
        for offset in (10, 6130 + 67, 6130 + 87, 6130 + 127, -1):
            changed = bytearray(wire)
            changed[offset] ^= 1
            with self.subTest(offset=offset), self.assertRaisesRegex(SystemExit, 'wire difference'):
                parity.compare(target, 'c', wire, changed, text, text)
        with self.assertRaisesRegex(SystemExit, 'wire difference'):
            parity.compare(target, 'missing', missing, missing[:-1], text, text)
        with self.assertRaisesRegex(SystemExit, 'target check'):
            parity.compare(target, 'c', wire, wire, text, text[:-1])
        with self.assertRaisesRegex(SystemExit, 'native C reader profile'):
            parity.vector(parity.FIXTURE, 'missing', profile.replace(b'x86_64', b'arm64'))

    def test_substituted_reader_stops_before_build(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            host = 'linux-x86_64'
            reader = root / 'vendor/cread' / host
            reader.mkdir(parents=True)
            shutil.copyfile(parity.ROOT / 'vendor/cread' / host / 'kova_cread.h', reader / 'kova_cread.h')
            (reader / 'libkova_cread.a').write_bytes(b'substituted')
            (root / 'compiler/src/c_table').mkdir(parents=True)
            with (patch.object(parity, 'ROOT', root), patch.object(parity, 'host_target', return_value=host),
                  self.assertRaisesRegex(SystemExit, 'libkova_cread.a')):
                parity.main(root / 'scratch', root / 'bin/kova')
