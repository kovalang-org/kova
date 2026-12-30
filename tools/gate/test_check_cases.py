"""The focused check pass must account for every staged case and every expected action."""

from contextlib import redirect_stderr, redirect_stdout
import io
import json
import os
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

import batch
import case_cache
import case_darwin
import case_files
import case_watch
import check_cases
import chunks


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

    def test_census_expects_the_files_a_tests_line_names(self):
        case = self.root / 'named'
        case.mkdir()
        (case / 'internals.txt').write_text('std\n')
        (case / 'main.kova').touch()
        flags = ['--internal-verify-lowered', '--internals=std', '--name=own lines']
        for line, target in [("--name='own lines' src/a.test.kova", 'src/a.test.kova'), ("--name='own lines'", 'main.kova')]:
            action = dict(kind='test_variant', variant=line, compiler_flags=flags)
            self.assertEqual(batch.facts_check.case_command(case, 'ordinary', action),
                             (['test', *flags, target], 1, 1))

    def test_census_requires_checks_and_exact_internal_actions(self):
        facts = batch.facts_check
        kova = self.root / 'kova'
        kova.touch()
        (self.root / 'kova-runtime').mkdir()
        cases = self.root / 'tests/cases/examples'
        for name in ('normal', 'internal', 'internal_extra'):
            case = cases / name
            case.mkdir(parents=True)
            (case / 'main.kova').touch()
            (case / 'expected.txt').write_text('1 test: 1 passed, 0 failed\nexit: 0\n')
        (cases / 'internal/internals.txt').write_text('std\n')
        foreign = cases / 'foreign'
        foreign.mkdir()
        (foreign / 'kova.toml').write_text('targets = ["android-arm64", "android-x86_64"]\n')
        refusal = b'kova.toml:1:1: error[package-target]: another machine\n1 error\n'
        (foreign / 'expected.txt').write_bytes(refusal + b'exit: 1\n')
        scratch = self.root / 'scratch'
        receipts = self.root / 'receipts'
        paths = chunks.case_paths(self.root)

        def guarded(jobs, selected, run):
            self.assertEqual(jobs, 3)
            for path in selected:
                with TemporaryDirectory() as tmp:
                    yield path, (run(path, Path(tmp)), self.cost)

        def invoke(argv, cwd, env):
            self.assertEqual(argv[0], kova)
            if cwd == foreign:
                return 1, refusal, b''
            if argv[1] == 'test':
                self.assertIn('--internals=std', argv)
                self.assertIn('--internal-verify-lowered', argv)
            counts = dict(expected=1, exported=1, validated=1, rows=0, actions=0)
            row = dict(input=str(cwd), counts=dict(checked=counts, specialized=counts),
                       profile=dict(check_cpu_ns=0, obligation_bodies=1, obligation_edges=2, obligation_transitions=1))
            (Path(env['KOVA_INTERNAL_FACTS_CENSUS']) / 'body.json').write_text(json.dumps(row))
            return 0, b'1 test: 1 passed, 0 failed\n' if argv[1] == 'test' else b'', b''

        def launch(argv, cwd, env, stdout):
            self.assertEqual(argv[2], chunks.PYTHON_RUNNER)
            with (patch.object(sys, 'argv', list(map(str, argv[2:]))), patch.dict(os.environ, env),
                  redirect_stdout(io.StringIO()) as log):
                rc = check_cases.main()
            stdout.write(log.getvalue().encode())
            return subprocess.CompletedProcess(argv, rc)

        with (patch.object(facts, 'ROOT', self.root), patch.object(facts, 'inputs', return_value=[]),
              patch('case_watch.guarded', guarded), patch('case_program.command', invoke),
              patch.object(case_cache, 'warm', return_value=self.root), patch('subprocess.run', launch),
              patch('resource.setrlimit'), redirect_stdout(io.StringIO())):
            facts.census(kova, scratch, [], chunks.PYTHON_RUNNER, receipts)
        identity = facts.read_json(receipts / 'identity.json')

        def validate():
            with patch.object(facts, 'benchmark_inputs', return_value=[]):
                return list(facts.census_rows(receipts, scratch, paths, identity))

        (receipts / 'benchmarks').mkdir()
        self.assertEqual(len(validate()), 4)
        normal = receipts / 'check/reports/normal/0.0/body.json'
        saved = normal.read_bytes()
        normal.unlink()
        with self.assertRaisesRegex(ValueError, 'normal/0.0: expected 1 facts'):
            validate()
        normal.write_bytes(saved)
        # The same test refusal with one foreign target still needs check's report.
        (foreign / 'kova.toml').write_text('targets = ["android-arm64"]\n')
        with self.assertRaisesRegex(ValueError, 'expected 1 facts'):
            validate()
        (foreign / 'kova.toml').write_text('targets = ["android-arm64", "android-x86_64"]\n')
        extra = receipts / 'check/reports/foreign/0.1/extra.json'
        extra.touch()
        with self.assertRaisesRegex(ValueError, 'expected 0 facts'):
            validate()
        extra.unlink()
        # A format probe can need the checker, independently of the case name.
        probe = receipts / 'ordinary/reports/internal/1.0/body.json'
        syntax = json.dumps({'syntax_only': facts.read_json(probe)['input']})
        probe.unlink()
        with self.assertRaisesRegex(ValueError, 'expected 1 facts'):
            validate()
        probe.write_text('')
        with self.assertRaises(json.JSONDecodeError):
            validate()
        probe.write_text(syntax)
        with self.assertRaisesRegex(ValueError, 'unexpected facts report'):
            validate()
        probe = probe.rename(probe.with_name('syntax.json'))
        self.assertEqual(len(validate()), 3)
        extra = probe.with_name('extra.json')
        extra.write_text(syntax)
        with self.assertRaisesRegex(ValueError, 'expected 1 facts'):
            validate()
        extra.unlink()
        test = receipts / 'ordinary/reports/internal/0.0/body.json'
        checked = test.read_text()
        test.write_text(json.dumps({'syntax_only': facts.read_json(test)['input']}))
        with self.assertRaisesRegex(ValueError, 'unexpected facts report'):
            validate()
        empty = json.loads(checked)
        for counters in [*empty['counts'].values(), empty['profile']]:
            counters.update(dict.fromkeys(counters, 0))
        test.write_text(json.dumps(empty))
        with self.assertRaisesRegex(ValueError, 'no checked bodies'):
            validate()
        test.write_text(checked)
        with self.assertRaisesRegex(ValueError, 'wrong facts compiler'):
            list(facts.census_rows(receipts, scratch, paths, dict(identity, runner='other')))
        body = receipts / 'check/reports/normal/0.0/body.json'
        body.rename(self.root / 'lost')
        with self.assertRaisesRegex(ValueError, 'expected 1 facts'):
            validate()
        (self.root / 'lost').rename(body)
        check = receipts / 'check/actions.jsonl'
        original = check.read_text()
        check.write_text(original.replace('"check","--release"', '"check"'))
        with self.assertRaisesRegex(ValueError, 'unexpected facts command'):
            validate()
        check.write_text(original)
        ordinary = receipts / 'ordinary/actions.jsonl'
        row = json.loads(ordinary.read_text())
        row['timing']['actions'][0]['compiler_flags'].remove('--internals=std')
        ordinary.write_text(json.dumps(row) + '\n')
        with self.assertRaisesRegex(ValueError, 'missing --internals'):
            validate()
        ordinary.write_text('')
        with self.assertRaisesRegex(ValueError, 'truncated'):
            validate()

    def test_full_release_chunk_needs_verification_on_both_compiler_commands(self):
        # Run the actual chunk and CLI in process. The stand-in compiler declines
        # unchecked compilations; drop the runner option as a negative control.
        root = self.root / 'checkout'
        case = root / 'tests/cases/programs/example'
        case.mkdir(parents=True)
        (case / 'main.kova').touch()
        (case / 'expected.txt').write_text('1 test: 1 passed, 0 failed\nexit: 0\n')
        (case / 'runs.txt').write_text('main\n')
        lane = chunks.Lane('release-compile', {'example'}, 24, 'release-compile')
        gate = batch.Gate(self.root, batch.development_roles(None), 'commit')
        gate.root = root
        gate.candidate.parent.mkdir(parents=True)
        gate.candidate.touch()
        (gate.artifacts / lane.name).mkdir()

        def guarded(jobs, cases, run):
            with TemporaryDirectory() as work:
                yield cases[0], (run(cases[0], Path(work)), self.cost)

        def invoke(argv, cwd, env):
            self.assertEqual(argv[0], gate.candidate.resolve())
            self.assertIn('--release', argv)
            if '--internal-verify-lowered' not in argv:
                return 125, b'', f'native {argv[1]} blocked: unchecked'.encode()
            return 0, b'1 test: 1 passed, 0 failed\n' if argv[1] == 'test' else b'', b''

        def launch(name, label, argv, **kwargs):
            kwargs['prepare']()
            if label == 'unchecked':
                argv.remove('--verify-lowered')
            with patch.object(sys, 'argv', list(map(str, argv[2:]))), redirect_stdout(io.StringIO()) as log:
                rc = check_cases.main()
            return batch.Step(name, label, rc, 1, 1, log.getvalue().splitlines())

        with (patch.object(gate, 'run', launch), patch.object(case_watch, 'guarded', guarded),
              patch('case_program.command', invoke), patch('resource.setrlimit'),
              patch.object(case_cache, 'warm', return_value=self.root)):
            rows, bad, errors = chunks.run_chunk(gate, lane, 'checked', ['example'], 1)
            self.assertEqual((bad, errors), (set(), []))
            self.assertEqual([a['kind'] for a in rows['example']['timing']['actions']], ['test_default', 'build'])
            for action in rows['example']['timing']['actions']:
                with self.subTest(action=action['kind']):
                    flags = action['compiler_flags']
                    self.assertIn('--internal-verify-lowered', flags)
                    action['compiler_flags'] = ['--release']
                    self.report.write_text(json.dumps(rows['example']) + '\n')
                    errors = check_cases.validate(self.report, {'example': case},
                                                  ['release-compile cases: 1 cases, 0 failed'], 'release-compile',
                                                  verify_lowered=True)
                    self.assertEqual(errors, ['example: missing verified release flags'])
                    action['compiler_flags'] = flags
            rows, bad, errors = chunks.run_chunk(gate, lane, 'unchecked', ['example'], 1)
            self.assertEqual((bad, rows['example']['status']), ({'example'}, 'decline'))
            self.assertTrue(errors)

    def test_fresh_case_and_warmup_entries(self):
        (self.case / 'main.kova').touch()
        compiler = self.root / 'compiler'
        compiler.write_text("""#!/bin/sh
if [ "$1" = --internal-lsp-worker ]; then
    echo '{"checked":true,"errors":[],"names":{"files":[{"path":"'"$PWD"'/main.kova","names":[]}]}}'
else
    [ "$1" = check ] || [ "$1" = build -a "$MARK" = warm ]
fi
""")
        compiler.chmod(0o700)
        run = check_cases.Run(compiler, self.root, 'check', None, None, False)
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
        self.assertEqual((row['status'], [action['kind'] for action in actions], message), ('pass', ['check'], 'editor names: example clean {}'))
        self.assertIs(execute(build, self.case / 'main.kova'), True)

    def test_only_darwin_fix_cpu_can_be_null(self):
        fix = self.cost | {'cpu_us': None}
        action = dict(kind='test_default', cost=self.cost, fix_rechecks=fix)
        with patch('sys.platform', 'darwin'):
            self.assertEqual(check_cases.action_key(action), ('test_default', None))
            self.assertFalse(case_watch.within_budget(fix))
            with self.assertRaisesRegex(ValueError, 'invalid action timing'):
                check_cases.action_key(action | {'cost': fix})
            for bad in (fix | {'wall_us': -1}, fix | {'wall_us': case_watch.WALL_US}, fix | {'cpu_us': False}):
                with self.assertRaisesRegex(ValueError, 'invalid fix timing'):
                    check_cases.action_key(action | {'fix_rechecks': bad})
            with self.assertRaises(KeyError):
                check_cases.action_key(action | {'fix_rechecks': {'wall_us': 1}})
        with patch('sys.platform', 'linux'), self.assertRaisesRegex(ValueError, 'invalid fix timing'):
            check_cases.action_key(action)

    def test_reaped_crash_tasks_must_retire_without_live_descendants(self):
        with (patch('case_coalition.coalition', return_value=7), patch('case_coalition.usage') as sample,
              patch('case_coalition.members', return_value=[8]), patch('time.sleep')):
            # Even after 15s the case budget, not a second timer, governs retirement.
            sample.side_effect = [(6, 5), (2, 6), (1, 7)]
            with patch('time.monotonic', side_effect=[0, 16]), patch('sys.stderr', new_callable=io.StringIO) as log:
                self.assertEqual(case_darwin.remaining_tasks(8, 'panic'), 1)
                self.assertIn('settled after 16.000s', log.getvalue())

    def test_only_a_descendant_that_stays_counts_as_a_survivor(self):
        with (patch('case_coalition.coalition', return_value=7), patch('case_coalition.usage') as sample,
              patch('case_coalition.members') as members, patch('time.sleep'), redirect_stderr(io.StringIO()) as log):
            members.side_effect = [[8, 9], [8]]
            sample.side_effect = [(3, 5), (2, 6), (1, 7)]
            self.assertEqual(case_darwin.remaining_tasks(8, 'cleanup'), 1)
            self.assertEqual(log.getvalue(), '')

            members.side_effect = [[8, 9], [8, 9]]
            sample.side_effect = [(3, 5), (2, 6)]
            with patch('time.monotonic', side_effect=[0, 0, 1]):
                self.assertEqual(case_darwin.remaining_tasks(8, 'cleanup'), 2)
            self.assertIn('2 tasks, leader 8, members [8, 9]', log.getvalue())

    def test_watchdog_requires_a_complete_meter(self):
        for cost in (None, {}, {'cpu_us': 0}, self.cost | {'extra': 1}, self.cost | {'wall_us': True},
                     self.cost | {'cpu_us': -1}, self.cost | {'cpu_us': '0'}, self.cost | {'wall_us': 300_000_000}):
            self.report.write_text(json.dumps([True, cost]))
            with self.subTest(cost=cost), self.assertRaises(ValueError):
                case_watch.read_result(self.report)
        self.report.write_text(json.dumps([True, self.cost]))
        self.assertEqual(case_watch.read_result(self.report), [True, self.cost])

    def test_drain_requires_an_empty_group_after_kill(self):
        (self.root / 'cgroup.events').write_text('populated 1\n')
        (self.root / 'cgroup.procs').touch()
        with (patch('case_watch.time.monotonic', side_effect=[0, 31]),
              self.assertRaisesRegex(RuntimeError, 'still populated after kill')):
            case_watch.drain(self.root)
        self.assertEqual((self.root / 'cgroup.kill').read_text(), '1')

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
            # launchd may still list the service for a moment after bootout.
            ctl.side_effect = [Mock(returncode=code) for code in (0, 0, 0, 113)]
            job.remove(recovery=True)
            ctl.side_effect = None
            ctl.return_value.returncode = 0
            with (patch('case_darwin.time.monotonic', side_effect=[0, 31]),
                  self.assertRaisesRegex(RuntimeError, 'cannot verify removal')):
                job.remove(recovery=True)

    def test_a_case_that_cannot_be_removed_fails_alone(self):
        def supervise(case, *_):
            if case.name == 'stuck':
                raise RuntimeError('cannot verify removal of it')
            return case.name

        cases = [self.root / name for name in ('first', 'stuck', 'last')]
        with patch('case_darwin.supervise', supervise), redirect_stderr(io.StringIO()) as log:
            self.assertEqual(list(case_darwin.guarded(2, cases, None, 1, 1)),
                             list(zip(cases, ('first', None, 'last'))))
        self.assertIn('FAIL stuck: RuntimeError: cannot verify removal of it', log.getvalue())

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

    def test_mac_prerequisites_do_not_probe_linux_cpu_flags(self):
        needs = self.case / 'needs.txt'

        def missing(text):
            needs.write_text(text)
            return case_files.missing(self.case, self.root, ['cc'], 'macos-arm64')

        with patch('sys.platform', 'darwin'):
            self.assertEqual(missing('targets: linux-arm64'), 'the build is for `macos-arm64`, not `linux-arm64`')
            self.assertEqual(missing('targets: macos-arm64\ncpu: sse2 avx'), 'the CPU lacks `sse2`')
            self.assertEqual(missing('tools: absent-kova-tool'), 'there is no `absent-kova-tool` on the PATH')
            self.assertEqual(missing('absent-kova-header.h'), 'the C compiler finds no `absent-kova-header.h`')
            self.assertIsNone(missing('targets: linux-arm64 macos-arm64\ntools: cc\nstddef.h'))

    def test_not_run_must_be_justified(self):
        row = self.row | {'status': 'not-run', 'timing': self.cost | {'actions': []}}
        self.assertTrue(self.verdict(row))
        self.lines += ['skip example: the build is for `linux-x86_64`, not `windows-arm64`, '
                       'which its `needs.txt` names; expected.txt kept',
                       'cases: 1 case(s) skipped for missing prerequisites, named above']
        self.assertTrue(self.verdict(row))
        (self.case / 'needs.txt').write_text('targets: windows-arm64\n')
        self.assertFalse(self.verdict(row))
        self.assertTrue(self.verdict(self.row))
        self.lines = self.lines[:1]
        self.assertTrue(self.verdict(row))
        (self.case / 'needs.txt').unlink()
        (self.case / 'internals.txt').touch()
        self.assertFalse(self.verdict(row))

    def test_a_refused_case_may_report_more_errors_than_its_snapshot_never_fewer(self):
        want = (b'3 errors', False)
        for shown in (b'3 errors', b'7 errors'):
            self.assertTrue(check_cases.matches(*want, 1, b'detail\n' + shown + b'\n', b''))
        for code, shown in ((1, b'2 errors\n'), (1, b'0 errors\n'), (1, b''), (1, b'5 warnings\n'), (1, b'4 errors, 1 warning\n'),
                            (0, b'3 errors\n'), (0, b''), (2, b'3 errors\n')):
            with self.subTest(code=code, shown=shown):
                self.assertFalse(check_cases.matches(*want, code, shown, b''))
        for valid in (b'2 tests: 2 passed, 0 failed', b'2 warnings'):
            self.assertTrue(check_cases.matches(valid, False, 0, b'', b''))
            self.assertFalse(check_cases.matches(valid, False, 1, b'1 error\n', b''))

    def test_fewer_errors_only_for_a_listed_case_with_its_two_counts(self):
        (name, (snapshot, shown)), *_ = check_cases.FEWER_IN_CHECK.items()
        want = (b'%d errors' % snapshot, False)
        self.assertTrue(check_cases.matches(*want, 1, b'%d errors\n' % shown, b'', name))
        self.assertFalse(check_cases.matches(*want, 1, b'%d errors\n' % (shown - 1), b'', name))
        self.assertFalse(check_cases.matches(*want, 1, b'%d errors\n' % shown, b'', 'another'))
        self.assertFalse(check_cases.matches(b'%d errors' % (snapshot + 1), False, 1, b'%d errors\n' % shown, b'', name))

    def test_census_requires_a_confirmed_target_refusal(self):
        (self.case / 'main.kova').touch()
        refusal = b'kova.toml:1:1: error[package-target]: another machine\n1 error\n'
        other = b'kova.toml:1:1: error[other]: expected error[package-target]: here\n1 error\n'
        for code, output in [(0, refusal), (2, refusal), (1, other)]:
            with self.subTest(code=code, output=output):
                self.expected.write_bytes(output + b'exit: %d\n' % code)
                self.assertFalse(check_cases.target_refusal(self.case))
                self.expected.write_bytes(refusal + b'exit: 1\n')
                with (TemporaryDirectory() as work, patch.dict(os.environ, KOVA_INTERNAL_FACTS_CENSUS=work),
                      patch('case_program.command', return_value=(code, output, b''))):
                    row, _, _ = check_cases.check(self.root / 'compiler', self.case, Path(work), self.root / 'shared')
                    self.assertEqual(row['status'], 'fail')
        (self.case / 'kova.toml').write_text('targets = ["android-arm64"]')
        self.expected.write_bytes(refusal.replace(b'another machine', b'quoted error[type]') + b'exit: 1\n')
        self.assertFalse(check_cases.target_refusal(self.case))

    def test_check_can_take_the_sole_target_that_test_cannot_run(self):
        manifest = self.case / 'kova.toml'
        self.expected.write_bytes(b'kova.toml:3:1: error[package-target]: another machine\n1 error\nexit: 1\n')
        with patch.object(case_files, 'HOST', 'linux-x86_64'):
            for targets, clean in [('"windows-arm64"', True), ('"linux-arm64"', True), ('"linux-x86_64"', False),
                                   ('"windows-arm64", "linux-arm64"', False), ('"unknown"', False)]:
                manifest.write_text(f'targets = [{targets}]')
                want = check_cases.expected(self.case)
                self.assertEqual(check_cases.matches(*want, 0, b'', b''), clean)
                self.assertFalse(check_cases.matches(*want, 0, b'1 error\n', b''))
            manifest.write_text('targets = ["windows-arm64"]')
            self.expected.write_bytes(b'error[package-target]\nerror[type]\n2 errors\nexit: 1\n')
            self.assertFalse(check_cases.matches(*check_cases.expected(self.case), 0, b'', b''))
            self.assertFalse(check_cases.target_refusal(self.case))

    def test_count_before_fix_reports_and_build_only_exception(self):
        self.expected.write_bytes(b'error[c-link]\n1 error, 1 warning\n\nfix of x\n2 errors\nexit: 1\n\nrun: x\n')
        want = check_cases.expected(self.case)
        self.assertEqual(want, (b'1 error, 1 warning', True))
        self.assertTrue(check_cases.matches(*want, 1, b'detail\n1 error, 1 warning\n', b''))
        self.assertTrue(check_cases.matches(*want, 0, b'', b''))
        self.assertFalse(check_cases.matches(*want, 1, b'1 error\n', b''))
        self.assertFalse(check_cases.matches(*want, 0, b'', b'unexpected'))
        override = self.case / ('expected-macos.txt' if sys.platform == 'darwin' else 'expected-epoll.txt')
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

    def test_pack_comparison_needs_the_sole_targets_runtime(self):
        kova = self.root / 'kova'
        manifest = self.case / 'kova.toml'
        manifest.write_text('targets = ["windows-arm64"]')
        row, actions, _ = check_cases.check(kova, self.case, self.root, self.root, packs=True)
        self.assertEqual((row['status'], row['missing_runtime'], actions), ('not-run', 'windows-arm64', []))
        self.report.write_text(json.dumps(row | {'timing': self.cost | {'actions': actions}}) + '\n')

        def validate():
            return check_cases.validate(self.report, {'example': self.case}, self.lines, pack_compiler=kova)

        self.assertFalse(validate())
        self.assertTrue(self.verdict())  # The ordinary check still runs.
        manifest.write_text('targets = ["windows-arm64",]')  # Valid TOML, not a Kova target list.
        self.assertIn('example: wrong missing runtime', validate())
        manifest.write_text('targets = ["windows-arm64"]  # cross build')
        self.assertFalse(validate())
        (self.root / 'kova-runtime/aarch64-windows').mkdir(parents=True)
        self.assertTrue(validate())
        manifest.write_text('targets = ["windows-x86_64", "linux-x86_64"]')
        self.assertTrue(validate())
        manifest.write_text('targets = ["windows-x86_64"')
        self.assertTrue(validate())

    def test_std_pack_fragments_match_what_source_compiles(self):
        """Each fault alone is red: only an image that is exactly what the source compiles to passes."""
        (self.case / 'main.kova').touch()
        entry = b'frag\thosted\tmain\tkey\ta\tb\tc\td\te\n'
        std = b'frag\twritten\tstd.f\tkey\t1\t2\t3\t4\t5\n'
        packed = std.replace(b'key', b'pack:std')
        good = entry + packed
        faults = {'other order': packed + entry, 'missing': packed,
                  'changed code': good.replace(b'\t2\t', b'\t9\t'), 'changed PC rows': good.replace(b'\t5\n', b'\t9\n'),
                  'only in the pack': good + packed.replace(b'std.f', b'std.gone'), 'taken twice': good + packed,
                  'other form': good.replace(b'written', b'hosted'), 'unknown form': good.replace(b'written', b'other'),
                  'short row': good.replace(b'\t5\n', b'\n')}

        def run(installed, source=entry + std, results=((0, b'', b''),) * 2):
            def command(argv, cwd, env):
                phase = len(calls) % 3
                self.assertEqual(env.get('KOVA_INTERNAL_NO_STD_PACK'), None if phase == 2 else '1')
                self.assertEqual(env['KOVA_CACHE'], '0')
                self.assertEqual(env['KOVA_INTERNAL_STD_PACK_DIFF'], '1')
                calls.append(argv[1])
                (cwd / '.fragment-results').write_bytes(installed if phase == 2 else source)
                return results[phase == 2]

            calls = []
            with TemporaryDirectory() as work, patch('case_program.command', command):
                return check_cases.check('kova', self.case, Path(work), self.root, packs=True), calls

        (row, actions, message), calls = run(good)
        self.assertEqual(row['status'], 'pass', message)
        self.assertEqual(calls, [command for command in ('build', 'run', 'test', 'test') for _ in range(3)])
        self.assertEqual(message.splitlines(), [
            *(f'std pack matched: example {command} hosted=0 written=1' for command in ('build', 'run', 'test')),
            'std pack matched: example release functions=0'])

        def validate(plan):
            self.row['timing']['actions'] = plan
            self.report.write_text(json.dumps(self.row) + '\n')
            return check_cases.validate(self.report, {'example': self.case}, self.lines, pack_compiler=self.root / 'kova')

        self.assertFalse(validate(actions))
        self.assertTrue(validate(actions[:-1]))
        # No hit passes the case, with zeroes in its receipt: verdicts.pack_diff refuses a pass without hits.
        self.assertIn('hosted=0 written=0', run(entry + std)[0][2])
        for fault, installed in faults.items():
            with self.subTest(fault=fault):
                self.assertNotEqual(installed, good)
                (row, _, message), _ = run(installed)
                self.assertEqual(row['status'], 'fail')
                self.assertIn('pack build', message)
        for fault, source in (('source from a pack', good), ('source twice', entry + std + std)):
            with self.subTest(fault=fault):
                self.assertEqual(run(good, source)[0][0]['status'], 'fail')
        for pack in ((1, b'', b''), (0, b'other', b''), (0, b'', b'warning')):
            with self.subTest(pack=pack):
                self.assertEqual(run(good, results=((0, b'', b''), pack))[0][0]['status'], 'fail')
        self.assertEqual(run(good, results=((2, b'', b''),) * 2)[0][0]['status'], 'fail')

    def test_release_callers_are_told_the_same_from_a_pack_as_from_source(self):
        def fact(name, effect=b'Read', lanes=b'[Ptr] null [] home=false'):
            return b'facts\twritten\tkova|' + name + b'\t' + lanes + b'\tAccess{ memory: ' + effect + b' }'
        def record(name, effect=b'Read'):
            return b'facts\twritten\trecord|' + name + b'\tAccess{ memory: ' + effect + b' }'
        def frag(key, name):
            return b'frag\twritten\tkova|' + name + b'\t' + key + b':written:f\t1\t2\t3\t4\t5'
        # The program calls `f`, which calls `g`: from the pack only `f` is one of its own entries.
        source = [fact(b'f'), fact(b'g'), frag(b'raw', b'f'), frag(b'raw', b'g')]
        packed = [frag(b'pack', b'f'), frag(b'pack', b'g'), frag(b'pack', b'copy')]
        records = [record(b'f'), record(b'g')]
        self.assertEqual(check_cases.same_facts(source, [fact(b'f'), *records, *packed]), 2)
        self.assertEqual(check_cases.same_facts(source, source), 0)
        for told in (fact(b'f', b'Unknown'), fact(b'f', lanes=b'[Ptr, Ptr] null [] home=false'), fact(b'f') + b'\tmore'):
            with self.subTest(told=told), self.assertRaisesRegex(ValueError, 'what callers of'):
                check_cases.same_facts(source, [told, *records, *packed])
        for wrong in ([record(b'f'), record(b'g', b'Unknown')], [*records, record(b'h')]):
            with self.subTest(wrong=wrong), self.assertRaisesRegex(ValueError, "the pack's"):
                check_cases.same_facts(source, [fact(b'f'), *wrong, *packed])
        with self.assertRaisesRegex(ValueError, 'from source took'):
            check_cases.same_facts([fact(b'f'), *packed], source)
        seeded = b'facts\twritten\t1:image\tseed=true'
        installed = [fact(b'f'), *records, *packed]
        self.assertEqual(check_cases.same_facts([seeded, *source], [seeded, *installed]), 2)
        for other in ([], [seeded.replace(b'true', b'false')]):
            with self.subTest(other=other), self.assertRaisesRegex(ValueError, "what callers of b'1:image'"):
                check_cases.same_facts([seeded, *source], [*other, *installed])

    def test_worker_compares_c_columns_as_characters(self):
        header = self.case / 'c.h'
        header.write_text('\ufeff/* 💡 */ bad x;\n')
        job = Mock(cwd=self.case, work=self.root, dev=True, env={}, target='.')
        error = dict(path=str(header), range=[0, 10, 0, 10], name='c-header', warning=False, message='bad')
        out = json.dumps(dict(checked=True, errors=[error])).encode()
        with patch('case_program.command', return_value=(0, out, b'')):
            self.assertIsNone(check_cases.worker_check(job, b'c.h:1:9: error[c-header]: bad\n'))

    def test_worker_checks_unknown_forms_and_stopped_walks(self):
        path = str(self.case / 'main.kova')
        opened = [dict(path=path, text='"💡" future(word)')]
        rows = [[0, 12, 0, 16, 0, 0, 0]]
        answer = dict(names=dict(files=[dict(path=path, names=rows)]), errors=[])
        census = check_cases.worker_census.worker
        with self.assertRaisesRegex(ValueError, 'absent.*future'):
            census(opened, answer)
        answer['errors'].append(dict(path=path, warning=False))
        counts = census(opened, answer)
        self.assertIn("'absent': 1", counts)
        self.assertIn("'unresolved': 1", counts)
        rows[0][3] -= 1
        with self.assertRaisesRegex(ValueError, 'is not'):
            census(opened, answer)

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

    @patch("check_cases.worker_check", return_value=None)
    def test_messages_must_not_depend_on_the_order_the_bodies_are_checked_in(self, worker):
        (self.case / 'main.kova').touch()
        self.expected.write_bytes(b'error[a]: x\nerror[a]: y\n2 errors\nexit: 1\n')
        compiler = self.root / 'compiler'
        for backwards, status in ('y x', 'pass'), ('x z', 'fail'):
            compiler.write_text(f'#!/bin/sh\nset -- x y\n[ -z "$KOVA_INTERNAL_CHECK_BACKWARDS" ] || set -- {backwards}\n'
                                'printf "error[a]: %s\\nerror[a]: %s\\n2 errors\\n" "$@"\nexit 1\n')
            compiler.chmod(0o700)
            with self.subTest(status=status), TemporaryDirectory() as work:
                row, actions, _ = check_cases.check(compiler, self.case, Path(work), self.root / 'shared')
                self.assertEqual((row['status'], len(actions)), (status, 1))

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
            with patch.object(case_files, 'HOST', 'linux-x86_64'), self.assertRaises(SystemExit):
                check_cases.main()
            watch.assert_not_called()
            self.assertEqual(check_cases.main(), 2)
            watch.assert_called_once()
        # A hung worker or one leaving a child behind returns no timing receipt.
        self.assertTrue(check_cases.validate(self.report, {'example': self.case},
                                             ['linux-arm64 cases: 1 cases, 1 failed'], 'written-static', target))
