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


class Replay(unittest.TestCase):
    def test_a_compiler_path_with_spaces_needs_two_matching_replays(self):
        command = r'"D:\source tree\kova.exe" test --release --name="a test" --seed=43'
        pair = f'    replay (cmd): {command} src/t.kova\n    replay (PowerShell): & {command} "src/t.kova"'
        kova = r'D:\source tree\kova.exe'
        folded = compiler_run.paired_replays(pair, kova)
        self.assertEqual(folded, '    replay: $KOVA test --release --name="a test" --seed=43 src/t.kova')
        self.assertEqual(compiler_run.paired_replays(pair, 'another.exe'), pair)
        self.assertNotEqual(compiler_run.paired_replays(pair.replace('43', '42'), kova), folded)
        for word in ('source', 'release', 'a test', '43', 'src/t.kova'):
            changed = pair.replace(word, 'other', 1)
            self.assertEqual(compiler_run.paired_replays(changed, kova), changed)

    def test_only_the_named_driver_in_the_header_diagnostic(self):
        for driver in ('x86_64-w64-mingw32-clang', 'aarch64-w64-mingw32-clang'):
            path = f'D:/kit/bin/{driver}.exe'
            message = f'C for Windows uses the headers of `{path}`, missing a.h: {path}'
            normalize = lambda line: compiler_run.header_driver(line, Path('D:/kit/bin'), True)
            self.assertEqual(normalize(message), message.replace(path, f'$MINGW/bin/{driver}', 1))
            for other in (path + '.old', path[:-4], path.replace('kit', 'other')):
                changed = message.replace(path, other)
                self.assertEqual(normalize(changed), changed)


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

    def test_bootstrap_runs_only_the_sample_not_the_cross_built_unit_tests(self):
        (self.root / 'sample.json').write_text('["one"]')
        (self.root / 'tests.json').write_text('not selected')
        with mock.patch.object(compiler_run, 'tests', side_effect=AssertionError):
            self.assertEqual(self.run_with(SAME, '--sample'), 0)
            self.assertEqual(self.run_with(SAME.replace('1 error', 'no'), '--sample'), 1)

    def test_only_the_requested_processors_headers_are_interchangeable_with_shared_headers(self):
        for target, arch, other in [('arm64', 'aarch64', 'x86_64'), ('x86_64', 'x86_64', 'aarch64')]:
            command = ['check', f'--target=windows-{target}', '.']
            (self.root / 'commands.json').write_text(json.dumps({'one': [[command, '.', {}, None]]}))
            source = f"print('{self.root}/mingw/generic-w64-mingw32/include/a.h')"
            self.assertEqual(self.run_with(source, '--record'), 0)
            self.assertEqual(self.run_with(source.replace('generic', arch)), 0)
            self.assertEqual(self.run_with(source.replace('generic', other)), 1)

    def test_a_named_unit_test_must_run(self):
        self.known({'test missing': 'why'})
        self.assertEqual(self.run_with(SAME), 1)
        self.assertIn('FAIL not run: test missing', self.out.getvalue())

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
