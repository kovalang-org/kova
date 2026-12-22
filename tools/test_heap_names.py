"""Checks of the recorded macOS names; run with python3 -B tools/test_heap_names.py."""

import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import heap_names


class MacNames(unittest.TestCase):
    def setUp(self):
        self.path = Path(self.enterContext(TemporaryDirectory()), 'macos.json')
        self.enterContext(patch.object(heap_names, 'MACOS', self.path))
        self.enterContext(patch.object(heap_names, 'heap_digest', return_value='now'))

    def record(self, **changes):
        self.path.write_text(json.dumps(dict(mimalloc='now', macos=heap_names.MACOS_MIN, compiler='c', names=['mac'])
                                        | changes))

    def on(self, system):
        self.enterContext(patch.object(heap_names.platform, 'system', return_value=system))
        self.enterContext(patch.object(heap_names.platform, 'machine', return_value='arm64'))

    def test_elsewhere_the_record_serves_only_the_sources_it_was_made_from(self):
        self.on('Linux')
        self.record()
        self.assertEqual(heap_names.macos_names({'both'}, True), ['mac'])
        for stale in (dict(mimalloc='before'), dict(macos='1.0')):
            self.record(**stale)
            for check in (True, False):
                with self.subTest(stale=stale, check=check), self.assertRaisesRegex(SystemExit, 'on an arm64 Mac'):
                    heap_names.macos_names({'both'}, check)

    def test_a_mac_compiles_and_records_them(self):
        self.on('Darwin')
        self.record(mimalloc='before')
        fresh = dict(mimalloc='now', macos=heap_names.MACOS_MIN, compiler='Apple', names=['new'])
        self.enterContext(patch.object(heap_names, 'macos_record', return_value=fresh))
        with self.assertRaisesRegex(SystemExit, 'out of date'):
            heap_names.macos_names({'both'}, True)
        self.assertEqual(heap_names.macos_names({'both'}, False), ['new'])
        self.assertEqual(json.loads(self.path.read_text()), fresh)
        self.record(names=['new'])  # by another compiler: still current
        self.assertEqual(heap_names.macos_names({'both'}, True), ['new'])


if __name__ == '__main__':
    unittest.main()
