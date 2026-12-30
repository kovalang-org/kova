"""Negative controls for the independent C table vectors."""
from pathlib import Path
import shutil
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import c_table_parity as parity


def profile(target):
    triple = parity.TRIPLES[target]
    if target == 'macos-arm64':
        return b'KCP\x01' + len(triple).to_bytes(4, 'little') + triple + bytes(6)
    return (b'KCP\x01' + len(triple).to_bytes(4, 'little') + triple + b'\x01'
            + b'\x04\x00\x00\x00host' + b'\x03\x00\x00\x00cpu' + bytes(5))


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

    def test_arm_targets_have_their_own_tables_and_triples(self):
        x86 = parity.vector(parity.FIXTURE, 'missing', profile('linux-x86_64'))
        for target in ('linux-arm64', 'macos-arm64'):
            with self.subTest(target=target):
                wire = parity.vector(parity.FIXTURE, 'missing', profile(target), target)
                self.assertNotEqual(wire[:177], x86[:177])
                self.assertIn(parity.TRIPLES[target], wire)
                # The rest of the receipt, after the profile's strings.
                self.assertTrue(wire.endswith(x86[-41:]))
                self.assertEqual(len(parity.vector(parity.FIXTURE, 'c', profile(target), target)[:6130]), 6130)
                with self.assertRaisesRegex(SystemExit, 'native C reader profile'):
                    parity.vector(parity.FIXTURE, 'missing', profile('linux-x86_64'), target)
                with (patch.dict(parity.ARM_SHA256, {(target, 'missing'): '0' * 64}),
                      self.assertRaisesRegex(SystemExit, 'archived table changed')):
                    parity.vector(parity.FIXTURE, 'missing', profile(target), target)

    def test_macos_clang_drift_and_missing_tools(self):
        with TemporaryDirectory() as tmp, patch.object(parity.subprocess, 'check_output') as clang:
            root = Path(tmp)
            clang.side_effect = FileNotFoundError('xcrun')
            with self.assertRaisesRegex(SystemExit, 'Command Line Tools'):
                parity.macos_checks()
            # A macro absent from both Clang dumps can still be defined by the reader.
            clang.side_effect = None
            clang.return_value = '#define __ARM_FEATURE_FRINT 1\n'

            def read(*args):
                header = (root / 'cpu.h').read_text()
                self.assertIn('#if !defined(__ARM_FEATURE_QRDMX)', header)
                (root / 'cpu.wire').write_bytes(b'match__ARM_FEATURE_FRINT_ok')

            with self.assertRaisesRegex(SystemExit, '__ARM_FEATURE_QRDMX.*rebuild'):
                parity.macos_cpu(root, read, parity.macos_checks())

    def test_substituted_reader_stops_before_build(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            host = 'linux-x86_64'
            reader = root / 'vendor/cread' / host
            reader.mkdir(parents=True)
            shutil.copyfile(parity.ROOT / 'vendor/cread' / host / 'kova_cread.h', reader / 'kova_cread.h')
            (reader / 'libkova_cread.a').write_bytes(b'substituted')
            (root / 'src/c_table').mkdir(parents=True)
            with (patch.object(parity, 'ROOT', root), patch.object(parity, 'host_target', return_value=host),
                  self.assertRaisesRegex(SystemExit, 'libkova_cread.a')):
                parity.main(root / 'scratch', root / 'bin/kova')
