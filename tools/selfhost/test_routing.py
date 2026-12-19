"""Only narrow a package or receipt run for a known source graph."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import routing


class Selection(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))
        self.write('kova.toml', 'name = "compiler"')
        self.write('src/input/linux.kova')
        self.write('src/shared/macos.kova', 'import compiler::input')
        self.write('src/shared/linux.kova')
        self.write('src/other/read.kova')
        self.write('src/other/read.test.kova', 'import compiler::input')
        self.write('cmd/tool/main.kova', 'import compiler::shared')
        for driver in ('shared', 'other', 'generated'):
            base = 'tests/' + driver
            self.write(base + '/kova.toml', '[deps.compiler]\npath = "../.."')
            self.write(base + '/src/main.kova', 'import compiler::' + driver)
            self.write(base + '/receipt.toml', 'generate = "fixture.py"' if driver == 'generated' else 'argv = []')

    def write(self, name, text=''):
        path = self.root / 'compiler' / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def test_transitive_users_across_hosts_and_test_only_imports(self):
        changed = ['compiler/src/input/linux.kova']
        self.assertEqual(routing.test_modules(self.root, changed), ['cmd/tool', 'src/input', 'src/other', 'src/shared'])
        self.assertEqual(routing.receipt_selection(self.root, changed), (['generated', 'shared'], ['other']))

    def test_deletion_rename_mixed_or_unknown_inputs_widen_both_selections(self):
        for extra in ('compiler/src/old/name.kova', 'compiler/src/generated.inc', 'tools/helper.py'):
            with self.subTest(extra=extra):
                changed = ['compiler/src/input/linux.kova', extra]
                self.assertIsNone(routing.test_modules(self.root, changed))
                self.assertIsNone(routing.receipt_selection(self.root, changed))
