"""The focused check pass must account for every staged case and every expected action."""

import json
import os
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import case_cache
import case_darwin
import case_files
import case_watch
import check_cases


class CheckCases(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))
        self.case = self.root / 'example'
        self.case.mkdir()
        self.expected = self.case / 'expected.txt'
        self.expected.write_bytes(b'exit: 0\n')
        self.report = self.root / 'report'
        self.lines = ['check cases: 1 cases, 0 failed']
        self.cost = {'cpu_us': 1, 'wall_us': 2}
        self.row = {'case': 'example', 'status': 'pass', 'class': 'eligible',
                    'timing': self.cost | {'actions': [{'kind': 'check', 'cost': self.cost}]}}

    def verdict(self, *rows):
        if rows:
            self.report.write_text(''.join(json.dumps(row) + '\n' for row in rows))
        return check_cases.validate(self.report, {'example': self.case}, self.lines)

    def test_fresh_case_and_warmup_entries(self):
        (self.case / 'main.kova').touch()
        compiler = self.root / 'compiler'
        compiler.write_text('#!/bin/sh\n[ "$1" = check ] || [ "$1" = build -a "$MARK" = warm ]\n')
        compiler.chmod(0o700)
        run = check_cases.Run(compiler, self.root, 'check', None, None, {}, False)
        build = case_cache.Build(compiler, 'warm', ['--release'], 0, dict(os.environ, MARK='warm'))

        def execute(entry, path):
            if sys.platform == 'darwin':
                [(case, (result, cost))] = case_watch.guarded(1, [path], entry)
                self.assertEqual(case, path)
                self.assertGreater(cost['cpu_us'], 0)
                self.assertGreater(cost['wall_us'], 0)
                return result
            return entry(path, self.root)

        row, actions, message = execute(run, self.case)
        self.assertEqual((row['status'], [action['kind'] for action in actions], message), ('pass', ['check'], ''))
        self.assertIs(execute(build, self.case / 'main.kova'), True)

    def test_guard_rejects_late_charges_survivors_and_missing_results(self):
        job = case_darwin.Job(self.root, 'test')
        with (patch.object(job, 'start', return_value=(7, 8)), patch('case_darwin.check_parent'),
              patch('case_coalition.coalition', return_value=7), patch('case_coalition.usage') as sample):
            (self.root / 'exit').write_text('[0, 1]')
            sample.side_effect = [(1, 5), (1, 10)]
            with self.assertRaisesRegex(RuntimeError, 'CPU limit'):
                job.watch(10, 1_000_000)
            sample.side_effect = None
            sample.return_value = (1, 5)
            with self.assertRaises(FileNotFoundError):
                job.watch(10, 1_000_000)
            # A descendant present at reap is a failure even if already gone
            # when the independent supervisor next samples the group.
            (self.root / 'result').write_text('true')
            (self.root / 'exit').write_text('[0, 2]')
            with self.assertRaisesRegex(RuntimeError, 'surviving descendant'):
                job.watch(10, 1_000_000)

    def test_supervisor_lost_after_bootout_still_requires_empty_coalition(self):
        job = case_darwin.Job(self.root, 'test')
        (self.root / 'identity').write_text('[7, 8]')
        with (patch.object(job, 'ctl') as ctl, patch('case_coalition.usage', side_effect=ProcessLookupError)):
            ctl.return_value.returncode = 113
            # Only recovery can accept an already destroyed coalition.
            with self.assertRaises(ProcessLookupError):
                job.remove()
            job.remove(recovery=True)
            ctl.assert_called_with('print', job.service)
            ctl.return_value.returncode = 0
            with self.assertRaisesRegex(RuntimeError, 'cannot verify removal'):
                job.remove(recovery=True)

    def test_report_and_total_are_independent(self):
        self.assertTrue(self.verdict())  # no report
        self.report.write_text('{"case":')
        self.assertTrue(self.verdict())
        self.report.write_text(json.dumps(self.row))  # final record not terminated
        self.assertTrue(self.verdict())
        self.report.write_text('')
        self.assertTrue(self.verdict())
        self.assertTrue(self.verdict(self.row, self.row))
        self.assertTrue(self.verdict(self.row | {'case': 'other'}))
        self.assertTrue(self.verdict(self.row | {'timing': self.cost | {'actions': []}}))
        self.assertTrue(self.verdict(self.row | {'timing': self.cost | {'actions': [{'kind': 'build', 'cost': self.cost}]}}))
        wrong_action = {'kind': 'check', 'cost': self.cost, 'variant': 'check --apply=all'}
        self.assertTrue(self.verdict(self.row | {'timing': self.cost | {'actions': [wrong_action]}}))
        self.assertTrue(self.verdict(self.row | {'class': 'host-only'}))
        for bad in ({'cpu_us': 60_000_000}, {'wall_us': 300_000_000}, {'actions': [{'kind': 'check'}]}):
            self.assertTrue(self.verdict(self.row | {'timing': self.row['timing'] | bad}))
        self.assertFalse(self.verdict(self.row))
        self.lines = ['check cases: 2 cases, 0 failed']
        self.assertTrue(self.verdict(self.row))

    def test_not_run_must_be_justified(self):
        row = self.row | {'status': 'not-run', 'timing': self.cost | {'actions': []}}
        self.assertTrue(self.verdict(row))
        self.lines += ['skip example: the build is for `linux-x86_64`, not `macos-arm64`, '
                       'which its `needs.txt` names; expected.txt kept',
                       'cases: 1 case(s) skipped for missing prerequisites, named above']
        self.assertTrue(self.verdict(row))
        (self.case / 'needs.txt').write_text('targets: macos-arm64\n')
        self.assertFalse(self.verdict(row))
        self.assertTrue(self.verdict(self.row))
        self.lines = self.lines[:1]
        self.assertTrue(self.verdict(row))
        (self.case / 'needs.txt').unlink()
        (self.case / 'internals.txt').touch()
        self.assertFalse(self.verdict(row))

    def test_count_before_fix_reports_and_build_only_exception(self):
        self.expected.write_bytes(b'error[c-link]\n1 error, 1 warning\n\nfix of x\n2 errors\nexit: 1\n\nrun: x\n')
        want = check_cases.expected(self.case)
        self.assertEqual(want, (b'1 error, 1 warning', True))
        self.assertTrue(check_cases.matches(*want, 1, b'detail\n1 error, 1 warning\n', b''))
        self.assertTrue(check_cases.matches(*want, 0, b'', b''))
        self.assertFalse(check_cases.matches(*want, 1, b'1 error\n', b''))
        self.assertFalse(check_cases.matches(*want, 0, b'', b'unexpected'))
        override = self.case / 'expected-epoll.txt'
        override.write_bytes(b'# different\nerror[c-link]\nerror[type]\n2 errors\nexit: 1\n')
        self.assertFalse(check_cases.matches(*check_cases.expected(self.case), 0, b'', b''))
        override.write_bytes(b'no reason\nexit: 0\n')
        with self.assertRaises(ValueError):
            check_cases.expected(self.case)
        override.unlink()
        self.expected.write_bytes(b'1 error\n')
        with self.assertRaises(ValueError):
            check_cases.expected(self.case)

    def test_fixture_flags_use_single_quotes_and_stop_at_the_program(self):
        runs = self.case / 'runs.txt'
        for line in ('main --sanitize', '"--sanitize" main', '--sanitize X=1 --release main', "--sanitize 'oops"):
            runs.write_text(line)
            self.assertEqual(case_files.case_class(self.case), 'eligible', line)
        runs.write_text("'--sanitize'=thread X='two words' main")
        self.assertEqual(case_files.case_class(self.case), 'sanitizer-only')

    def test_link_retarget_is_an_edit(self):
        link = self.case / 'alias'
        link.symlink_to('first')
        before = check_cases.inputs(self.case)
        link.unlink()
        link.symlink_to('second')
        self.assertNotEqual(before, check_cases.inputs(self.case))

    def test_internals_still_requires_a_valid_case_target(self):
        (self.case / 'internals.txt').touch()
        with self.assertRaisesRegex(ValueError, 'expected kova.toml'):
            check_cases.check('kova', self.case, self.root, self.root / 'shared')

    def test_check_cache_compares_both_streams_and_status_after_priming(self):
        (self.case / 'main.kova').touch()
        prime = (0, b'formatted', b'')
        cold = (1, b'diagnostic', b'')
        for bad in [(0, cold[1], b''), (1, b'changed', b''), (1, cold[1], b'warning'), (-9, b'', b'')]:
            with (self.subTest(bad=bad), TemporaryDirectory() as work,
                  patch('case_program.command', side_effect=[prime, cold, cold, bad])):
                row, actions, message = check_cases.check('kova', self.case, Path(work), self.root, 'check-cache')
                self.assertEqual(row['status'], 'fail')
                self.assertIn('reuse check', message)

    def test_fragment_cache_requires_fresh_matching_rows_and_real_replay(self):
        (self.case / 'main.kova').touch()
        frag = b'frag\thosted\tmain\tkey\n'

        def command(argv, cwd, env):
            nonlocal calls
            calls += 1
            if calls == 1:
                (cwd / 'main.kova').write_text('rewritten')
            else:
                self.assertEqual((cwd / 'main.kova').read_text(), 'rewritten')
            rows = frag if fault != 'pack' else frag.replace(b'key', b'pack:main')
            if calls == 3 and fault == 'changed':
                rows += frag
            if calls % 4 == 0:
                rows += {'store': b'store\t1\n', 'exact': b'world\texact\t3\t4\n'}.get(
                    fault, b'world\texact\t3\t0\nworld\tcarried\t0\t9\n')
            if fault != 'missing' or calls != 2:
                (cwd / '.fragment-results').write_bytes(rows)
            return 0, b'', b''

        for fault in ('missing', 'changed', 'miss', 'exact', 'store', 'pack'):
            with self.subTest(fault=fault), TemporaryDirectory() as work, patch('case_program.command', command):
                calls = 0
                row, actions, message = check_cases.check('kova', self.case, Path(work), self.root, 'fragment-cache')
                self.assertEqual(row['status'] == 'pass', fault in ('exact', 'store', 'pack'), message)
                self.assertFalse((self.case / 'main.kova').read_bytes())
                if row['status'] == 'pass':
                    self.row['timing']['actions'] = actions[:-1]
                    self.report.write_text(json.dumps(self.row) + '\n')
                    self.assertTrue(check_cases.validate(self.report, {'example': self.case}, self.lines,
                                                         cache='fragment-cache'))

    def test_target_and_silent_rewrite(self):
        (self.case / 'main.test.kova').touch()
        self.assertEqual(case_files.target(self.case), 'main.test.kova')
        (self.case / 'main.kova').touch()
        self.assertEqual(case_files.target(self.case), 'main.kova')
        compiler = self.root / 'compiler'
        compiler.write_text('#!/bin/sh\necho changed > main.kova\n')
        compiler.chmod(0o700)
        row, actions, message = check_cases.check(compiler, self.case, self.root, self.root / 'shared')
        self.assertEqual(row['status'], 'fail')
        self.assertEqual(len(actions), 1)
        self.assertIn('rewrote', message)

    def test_native_written_requires_direct_guarded_execution(self):
        target = 'linux-arm64'
        argv = ['check_cases.py', str(self.expected), str(self.root), '--mode=written-static',
                '--target=' + target, f'--report={self.report}']
        with (patch.object(case_files, 'HOST', target), patch.dict('os.environ', clear=True),
              patch('sys.argv', argv), patch('sys.stderr'), patch('sys.stdout'),
              patch.object(check_cases.resource, 'setrlimit'), patch('case_cache.warm', return_value=self.root),
              patch('case_watch.guarded', return_value=[(self.case, None)]) as watch):
            with patch.dict('os.environ', KOVA_INTERNAL_RUNNER='qemu'), self.assertRaises(SystemExit):
                check_cases.main()
            with patch('sys.argv', argv + ['--native-only', 'example', 'exclude']), self.assertRaises(SystemExit):
                check_cases.main()
            with patch.object(case_files, 'HOST', 'linux-x86_64'), self.assertRaises(SystemExit):
                check_cases.main()
            watch.assert_not_called()
            self.assertEqual(check_cases.main(), 1)
            watch.assert_called_once()
        # A hung worker or one leaving a child behind returns no timing receipt.
        self.assertTrue(check_cases.validate(self.report, {'example': self.case},
                                             ['linux-arm64 cases: 1 cases, 1 failed'], 'written-static', target))
