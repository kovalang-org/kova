#!/usr/bin/env python3
"""Tests for tools/compiler_run.py: a compiler that differs in anything fails, and so does one that doesn't answer."""

import contextlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

import compiler_run

# Stands for a compiler: prints where it runs, writes a file and refuses.
SAME = """import os, sys, time
print('checked', os.getcwd())
print('1 error', file=sys.stderr)
open('a.kova', 'w').write('fn a() {}')
sys.exit(1)
"""


@unittest.skipIf(sys.platform == 'win32', 'its compiler is a script')
class Compare(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        (self.root / 'cases/one').mkdir(parents=True)
        (self.root / 'cases/one/a.kova').write_text('fn a(){}')
        (self.root / 'commands.json').write_text(json.dumps({'one': [[['check', '.'], '.', {}, None]] * 2}))
        self.known({})
        self.assertEqual(self.run_with(SAME, '--record'), 0)

    def known(self, names):
        (self.root / 'known.json').write_text(json.dumps(names))

    def run_with(self, source, *more, seconds=60):
        kova = self.root / 'kova'
        kova.write_text(f'#!{sys.executable}\n{source}')
        kova.chmod(0o755)
        self.out = io.StringIO()
        self.out.reconfigure = lambda **_: None
        with mock.patch.object(sys, 'argv', ['compiler_run.py', str(kova), str(self.root), *more]), \
                mock.patch.object(compiler_run.llvm_mingw, 'programs', return_value=self.root / 'mingw/bin'), \
                mock.patch.object(compiler_run, 'SECONDS', seconds), contextlib.redirect_stdout(self.out):
            return compiler_run.main()

    def test_the_same_passes(self):
        self.assertEqual(self.run_with(SAME), 0)
        self.assertIn('1 of 1 cases the same, of them 1 of the 1 that `check` refuses', self.out.getvalue())

    def test_each_difference_fails(self):
        for a, b in (('1 error', '1 Error'), ("'checked'", "'checked '"), ('exit(1)', 'exit(2)'), ('fn a() {}', 'fn a() { }'),
                     ("'a.kova'", "'b.kova'"), ('sys.exit', "os.makedirs('left', exist_ok=True); sys.exit"),
                     ("'w')", "'w', newline='\\r\\n')"), ('fn a() {}', 'fn a() {}\\r')):
            with self.subTest(b):
                changed = SAME.replace(a, b)
                self.assertNotEqual(changed, SAME)
                if 'newline' in b:
                    changed = changed.replace('{}', '{}\\n')
                self.assertEqual(self.run_with(changed), 1)
                self.assertIn('FAIL one\n', self.out.getvalue())
                self.assertIn('0 of 1 cases the same', self.out.getvalue())

    def test_no_answer_is_never_the_same(self):
        late = 'import time; time.sleep(60)'
        self.known({'one': 'why'})
        for flags in ([], ['--record']):
            with self.assertRaisesRegex(SystemExit, 'one: over 1 s: kova check'):
                self.run_with(late, *flags, seconds=1)
        (self.root / 'commands.json').write_text('{}')
        self.assertEqual(self.run_with(SAME), 1)
        self.assertIn('FAIL not run: one', self.out.getvalue())

    def test_a_known_difference_never_excuses_a_different_build(self):
        (self.root / 'commands.json').write_text(json.dumps({'one': [[['build', '.'], '.', {}, None]]}))
        self.assertEqual(self.run_with(SAME, '--record'), 0)
        self.known({'one': 'another program result'})
        self.assertEqual(self.run_with(SAME.replace('fn a() {}', 'other bytes')), 1)
        self.assertIn('FAIL one', self.out.getvalue())

    def test_a_known_difference_passes_until_it_is_gone(self):
        self.known({'one': 'why'})
        self.assertEqual(self.run_with(SAME.replace('1 error', 'no')), 0)
        self.assertIn('known: 1 cases: why', self.out.getvalue())
        self.assertEqual(self.run_with(SAME), 1)


if __name__ == '__main__':
    unittest.main()
