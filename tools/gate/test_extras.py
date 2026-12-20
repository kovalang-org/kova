"""Exercise benchmark status checks without compiling or timing a benchmark."""

from contextlib import redirect_stdout
import io
from pathlib import Path
from subprocess import CompletedProcess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import extras


class BenchmarkStatus(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))
        self.kova = self.root / 'kova'
        self.commands = []
        self.elf = 'LOAD'
        self.lox = b'42\n'
        self.enterContext(patch.object(extras, 'call', self.call))
        self.enterContext(patch.object(extras, 'prepare_benchmark', lambda name, pkg: pkg.parent.mkdir()))
        self.enterContext(redirect_stdout(io.StringIO()))

    def call(self, argv, cwd, env, **kwargs):
        name = cwd.parent.parent.name
        if argv[0] == self.kova:
            self.assertEqual((env['CC'], env['KOVA_TEST_FRESH']), ('/bin/false', '1'))
            self.commands.append((name, cwd.parent.name, argv[1:-1]))
            (cwd / 'program').touch(mode=0o755)
            stdout = 'program\n'
        elif argv[0] == 'readelf':
            stdout = self.elf
        else:
            if name == 'lox':
                self.assertEqual(argv[1:], ['smoke.lox'])
                self.assertEqual((cwd / 'smoke.lox').read_text(), 'print 42;\n')
            stdout = self.lox if name == 'lox' else extras.expected_output(name)
        return CompletedProcess(argv, 0, stdout, b'')

    def run_fixture(self, name):
        extras.main([name, str(self.kova), str(self.root / name), '--verify-lowered'])

    def test_all_status_commands_verify_lowered(self):
        for name in extras.BENCHMARKS:
            self.run_fixture(name)
        classic = 'set sort map lru lox trees json'.split()
        both = 'sieve loc llm_server text_walks http_tls 10k 30k 100k plain24k generic300'.split()
        tests = ['map-cases', 'heap-strings']
        expected = [(name, tier, ['test' if name in tests else 'build', *flags, '--internal-verify-lowered'])
                    for name in classic + both + tests
                    for tier, flags in [('dev', []), ('release', ['--release'])]
                    if tier == 'release' or name not in classic]
        self.assertCountEqual(self.commands, expected)

    def test_rejects_dynamic_or_missing_load_segment(self):
        for self.elf in ('LOAD INTERP', 'LOAD NEEDED', ''):
            with self.subTest(elf=self.elf), self.assertRaisesRegex(ValueError, 'static executable'):
                self.run_fixture('lox')

    def test_rejects_changed_stdout(self):
        self.lox = b'43\n'
        with self.assertRaisesRegex(ValueError, 'unexpected output'):
            self.run_fixture('lox')
