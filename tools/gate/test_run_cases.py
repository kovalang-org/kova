"""Ordinary case contracts independent of a particular compiler install."""

import json
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import case_program as program
import case_snapshot as snapshot
import case_watch
import check_cases
import run_cases


class OrdinaryCases(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))
        self.case = self.root / 'example'
        self.case.mkdir()
        (self.case / 'main.kova').touch()
        self.expected = self.case / 'expected.txt'
        self.expected.write_bytes(b'1 test: 1 passed, 0 failed\nexit: 0\n')

    def test_parallel_priority_counts_variants_and_runs(self):
        cases = [self.case, self.root / 'second', self.root / 'third']
        for case in cases[1:]:
            case.mkdir()
            (case / 'runs.txt').write_text('main\n')
        (cases[2] / 'tests.txt').write_text('check\n')
        (self.case / 'tests.txt').write_text('# ignored\n\n# ignored\n')
        self.assertEqual(case_watch.dispatch_order(2, cases), [2, 1, 0])
        self.assertEqual(list(case_watch.dispatch_order(1, cases)), [0, 1, 2])

    def test_ordered_receipt_with_repeated_actions(self):
        (self.case / 'tests.txt').write_text('check --fixes\nbuild\nheap dev\n')
        (self.case / 'runs.txt').write_text('main\nmain\n')
        (self.case / 'host.c').touch()
        (self.case / 'docs.txt').write_text('--list\n')
        (self.case / 'internals.txt').write_text('std\n')
        cost = dict(cpu_us=1, wall_us=2)
        actions = [dict(kind=kind, cost=cost, **({'variant': line} if line else {})) for kind, line in [
            ('test_default', None), ('check', 'check --fixes'), ('build', 'build'), ('test_variant', 'heap dev'),
            ('run', 'main'), ('run', 'main'), ('host', None), ('doc', 'docs.txt'), ('format', None)]]
        report = self.root / 'report'

        def verdict(chosen, end='\n'):
            row = dict(case='example', status='pass', timing=dict(cost, actions=chosen))
            row['class'] = 'host-only'
            report.write_text(json.dumps(row) + end)
            return check_cases.validate(report, {'example': self.case}, ['cases: 1 cases, 0 failed'], 'ordinary')

        self.assertEqual(verdict(actions), [])
        self.assertTrue(verdict(actions, ''))
        self.assertTrue(verdict(actions, '\n{}\n'))
        self.assertTrue(verdict(actions[:4] + actions[5:]))
        self.assertTrue(verdict(actions[::-1]))
        self.assertTrue(verdict(actions + actions[-1:]))
        self.assertTrue(verdict([actions[0] | {'cost': {}}] + actions[1:]))
        # Only runs and hosts depend on the default test's success, not variants or docs.
        self.expected.write_bytes(b'1 error\nexit: 1\n')
        self.assertTrue(verdict(actions))
        self.assertEqual(verdict(actions[:4] + actions[7:]), [])

    def test_shared_edit_copy_and_split_streams(self):
        (self.case / 'tests.txt').write_text('check --apply=all\ncheck\ndev\n')
        (self.case / 'runs.txt').write_text("X='a b' main '' 'two words'\n")
        wanted = self.expected.read_bytes() + (
            b'\ntest: check --apply=all\nexit: 0\n\ntest: check\nedit\nexit: 0\n\ntest: dev\nedit\nexit: 0\n'
            b"\nrun: X='a b' main '' 'two words'\nstdout:\n| a b:two words\n(no newline at the end)\nstderr:\n| other\nexit: 3\n")
        self.expected.write_bytes(wanted)
        compiler = self.root / 'compiler'
        compiler.write_text('''#!/bin/sh
case "$1 $2" in
  'test --release') echo '1 test: 1 passed, 0 failed';;
  'check --release') if test "$3" = --apply=all; then echo edit > main.kova; else cat main.kova; fi;;
  'test main.kova') cat main.kova;;
  'run --release') test ! -s main.kova && test "$5" = -- && test -z "$6" || exit 4
    printf '%s:%s' "$X" "$7"; echo other >&2; exit 3;;
  'check --internal-format-probe') test ! -s main.kova;;
  *) exit 5;;
esac
''')
        compiler.chmod(0o700)
        work = self.root / 'first'
        work.mkdir()
        case = run_cases.Case(compiler, self.case, work, {'TMPDIR': str(self.root)}, [])
        case.run()
        self.assertFalse((self.case / 'main.kova').read_bytes())
        self.expected.write_bytes(wanted.replace(b'other', b'wrong'))
        work = self.root / 'another'
        work.mkdir()
        with self.assertRaisesRegex(ValueError, 'wrong'):
            run_cases.Case(compiler, self.case, work, case.env, []).run()

    def test_both_streams_are_pipes_and_drain_together(self):
        script = """import os, stat, sys
assert all(stat.S_ISFIFO(os.fstat(fd).st_mode) for fd in (1, 2))
sys.stderr.buffer.write(b'e' * 200000)
sys.stdout.buffer.write(b'one\\ntwo\\n')
"""
        for head, output in [(None, b'one\ntwo\n'), (1, b'one\n')]:
            result = program.command([sys.executable, '-c', script], self.root, None, head=head)
            self.assertEqual(result, (0, output, b'e' * 200000))

    def test_only_stack_overflow_frame_depth_can_vary(self):
        trace = 'stderr:\n| panic: stack overflow at a:1:1\n|   in f a:1:2 × 39\n'.encode()
        for text, ok in ((trace, True), (trace.replace(b'stderr', b'stdout'), False),
                         (trace.replace(b'stack overflow', b'oops'), False)):
            self.assertEqual(snapshot.matches(text, text.replace(b'39', b'40')), ok)
        self.assertFalse(snapshot.matches(trace, trace.replace(b'39', b'1')))
        self.assertFalse(snapshot.matches(trace, trace.replace(b'1:2', b'2:1')))

    def test_variants_and_bad_inputs(self):
        self.assertEqual(run_cases.variant("heap X='two words' dev --name='one two'"),
                         ('dev', ['--name=one two', '--internal-checked-heap'], {'X': 'two words'}, True))
        for line in ('heap --sanitize', "dev 'unfinished"):
            with self.assertRaises(ValueError):
                run_cases.variant(line)
        case = run_cases.Case('unused', self.case, self.root, {'TMPDIR': str(self.root)}, [])
        for line in ('X=x --release main', 'main | cat', 'main > file & kill -INT'):
            with self.assertRaises(ValueError):
                program.program(case, self.case, line)
        for output in (b'0 tests: 0 passed, 0 failed', b'2 tests: 1 passed, 0 failed', b''):
            with self.assertRaises(ValueError):
                snapshot.check_kind('example', output)

    def test_terminal_input_and_escapes(self):
        path = self.case / 'input'
        path.write_text(r"secret 'code: ' 'hi\x03\r'" + '\n')
        self.assertEqual(list(program.tty_steps(path))[0][1:], ('secret', b'code: ', b'hi\x03\r'))
        path.write_text(r"raw '' '\z'")
        with self.assertRaises(ValueError):
            list(program.tty_steps(path))
