"""Case execution contracts independent of a particular compiler install."""

import io
import json
import shutil
import signal
import subprocess
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import batch
import case_cache
import case_files
import case_program as program
import case_snapshot as snapshot
import case_watch
import check_cases
import check_trace
import run_cases


class RunCases(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.case = self.root / 'example'
        self.case.mkdir()
        (self.case / 'main.kova').touch()
        self.expected = self.case / 'expected.txt'
        self.override = self.case / ('expected-macos.txt' if sys.platform == 'darwin' else 'expected-epoll.txt')
        self.expected.write_bytes(b'1 test: 1 passed, 0 failed\nexit: 0\n')

    @patch('sys.platform', 'darwin')
    def test_mac_snapshot_retains_only_the_unavailable_redirect(self):
        override = self.case / 'expected-macos.txt'
        (self.case / 'expected-epoll.txt').write_text('# epoll\nexit: 1\n')
        self.assertEqual(case_files.snapshot(self.case), self.expected.read_bytes())
        override.write_bytes(b'#  \n')
        with self.assertRaisesRegex(ValueError, 'needs a # reason'):
            case_files.snapshot(self.case)
        note = b'note[threaded-io]: reason\n  location\n'
        (self.case / 'io-note.txt').touch()
        (self.case / 'runs.txt').write_text('main > /dev/full\nmain\n')
        wanted = (note + self.expected.read_bytes() + b'\nrun: main > /dev/full\nexit: 1\n'
                  b'\nrun: main\nstderr:\n| note[threaded-io]: reason\n|   location\nexit: 0\n')
        override.write_bytes(b'# platform\n' + wanted)
        self.assertEqual(case_files.snapshot_file(self.case), (override, b'# platform\n', wanted))
        exists = Path.exists
        with (patch.object(Path, 'exists', lambda path: str(path) != '/dev/full' and exists(path)),
              patch.object(program, 'command', side_effect=[(0, b'1 test: 1 passed, 0 failed\n', b''),
                                                          (0, b'', b''), (0, b'', b'')])):
            actions = []
            (self.root / 'work').mkdir()
            with patch('sys.stderr', new_callable=io.StringIO) as log:
                run_cases.Case('kova', self.case, self.root / 'work', {'TMPDIR': str(self.root)}, actions).run()
            self.assertIn('host lacks /dev/full', log.getvalue())
            expected = [('test_default', None), ('run', 'main'), ('format', None)]
            self.assertEqual(list(run_cases.expected_actions(self.case, 'ordinary')), expected)
            self.assertEqual([check_cases.action_key(a) for a in actions], expected)

    def test_every_pass_leaves_the_device_macos_lacks(self):
        exists = Path.exists
        with patch.object(Path, 'exists', lambda path: str(path) != '/dev/full' and exists(path)):
            for system, left in (('darwin', True), ('linux', False)):
                with patch('sys.platform', system):
                    for mode in ('ordinary', 'checked-heap', 'sanitized-runtime'):
                        self.assertEqual(run_cases.leaves(mode, 'run', [], ['main', '>', '/dev/full']), left)
                        self.assertFalse(run_cases.leaves(mode, 'run', [], ['main']))

    def test_a_stand_in_for_std_gets_the_files_it_lacks(self):
        (self.case / 'std-files.txt').write_text('library\n')
        (self.case / 'library/ascii').mkdir(parents=True)
        (self.case / 'library/ascii/ascii.kova').write_text('own')
        copy = run_cases.copy_case(self.case, self.root / 'copy') / 'library'
        std = Path(run_cases.__file__).resolve().parents[2] / 'lib/std'
        self.assertEqual({p.relative_to(copy) for p in copy.rglob('*') if p.is_file()},
                         {p.relative_to(std) for p in std.rglob('*.kova') if not p.name.endswith('.test.kova')})
        self.assertEqual((copy / 'ascii/ascii.kova').read_text(), 'own')
        self.assertEqual((copy / 'list.kova').read_text(), '')
        self.assertEqual([p.name for p in (self.case / 'library').iterdir()], ['ascii'])

    def test_fixture_archive(self):
        lib = self.case / 'libs' / 'demo'
        lib.mkdir(parents=True)
        (lib / 'demo.c').write_text('int answer(void) { return 42; }\n')
        case_files.environment(self.case, self.root, ['cc'])
        archive = self.root / 'libs' / self.case.name / 'libdemo.a'
        self.assertIn(b'demo.o', subprocess.check_output(['ar', 't', archive]).splitlines())

    def test_mach_symbols_strip_exactly_one_underscore(self):
        with (patch('sys.platform', 'darwin'), patch.object(program, 'command', return_value=(
                0, b'lib.a(member.o):\n00 T _hello\n00 T __other\n00 T ___asan_init\n', b''))):
            self.assertEqual(program.symbols('lib.a', '-g'), [b'_other', b'hello'])

    @unittest.skipUnless(sys.platform == 'darwin', 'Mach-O library and Apple nm')
    def test_mac_library_products_symbols_and_host(self):
        job = run_cases.Case('kova', self.case, self.root, {'TMPDIR': str(self.root)}, [])
        (self.case / 'host.c').write_text('#include "demo.h"\nint main(void) { return answer() != 42; }\n')
        source = self.root / 'demo.c'
        source.write_text('int answer(void) { return 42; }\n')
        obj = self.root / 'demo.o'

        def build(dest, *args, **kwargs):
            subprocess.run(['clang', '-c', source, '-o', obj], check=True)
            subprocess.run(['ar', 'rcs', dest / 'libdemo.a', obj], check=True)
            subprocess.run(['clang', '-dynamiclib', obj, '-o', dest / 'libdemo.dylib'], check=True)
            (dest / 'demo.h').write_text('// Link libdemo.a with -lm, or libdemo.dylib\nint answer(void);\n')
            return 0, b'', b''

        with patch.object(job, 'build', build):
            shown = program.host(job, self.case, '--sanitize')
        self.assertIn(b'library: demo.h libdemo.a libdemo.so\n', shown)
        self.assertNotIn(b'.dylib', shown)
        self.assertIn(b'symbols: answer\nhost:\nexit: 0\n', shown)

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

    def sweep(self, *results, verify_lowered=False):
        work = Path(self.enterContext(TemporaryDirectory(dir=self.root)))
        with patch.object(program, 'command', side_effect=results) as command:
            row, actions, message = run_cases.execute('kova', self.case, work, self.root, 'release-compile',
                                                      verify_lowered=verify_lowered)
        row['timing'] = dict(cpu_us=1, wall_us=2, actions=actions)
        self.assertEqual([check_cases.action_key(a) for a in actions],
                         [('test_default' if i == 0 else 'build', None) for i in range(len(results))])
        self.assertEqual(command.call_count, len(results), message)
        return row, [call.args[0] for call in command.call_args_list]

    def test_verified_ordinary_pass_checks_fixes_and_each_native_action(self):
        (self.case / 'tests.txt').write_text('dev\nbuild\n')
        (self.case / 'runs.txt').write_text('--sanitize main --program-argument\n')
        self.expected.write_bytes(self.expected.read_bytes() +
                                  b'\ntest: dev\nexit: 0\n\ntest: build\nexit: 0\n\nrun: --sanitize main --program-argument\nexit: 0\n')
        actions = []
        work = self.root / 'work'
        work.mkdir()
        job = run_cases.Case('kova', self.case, work, {'TMPDIR': str(work)}, actions, verify_lowered=True)
        passed = (0, b'1 test: 1 passed, 0 failed\n', b'')
        with patch.object(program, 'command', side_effect=[passed] + [(0, b'', b'')] * 4) as command:
            job.run()
        commands = [c.args[0] for c in command.call_args_list]
        self.assertEqual([c[1] for c in commands], ['test', 'test', 'build', 'run', 'check'])
        for argv in commands[:-1]:
            self.assertIn('--internal-verify-lowered', argv)
        self.assertNotIn('--program-argument', actions[3]['compiler_flags'])
        row = {'case': 'example', 'status': 'pass', 'class': 'sanitizer-only',
               'timing': dict(cpu_us=1, wall_us=2, actions=actions)}
        report = self.root / 'report'

        def errors():
            report.write_text(json.dumps(row) + '\n')
            return check_cases.validate(report, {'example': self.case}, ['cases: 1 cases, 0 failed'], 'ordinary',
                                        verify_lowered=True)

        self.assertFalse(errors())
        for action in actions[:-1]:
            action['compiler_flags'].remove('--internal-verify-lowered')
            self.assertEqual(errors(), ['example: missing verified ordinary flags'])
            action['compiler_flags'].append('--internal-verify-lowered')
        for index, flag in [(0, '--fixes'), (0, '--release'), (2, '--release'), (3, '--sanitize')]:
            flags = actions[index]['compiler_flags']
            flags.remove(flag)
            self.assertTrue(errors())
            flags.append(flag)
        actions[1]['compiler_flags'].append('--release')
        self.assertTrue(errors())

    def test_verified_diagnostic_rejects_a_wrong_fix(self):
        output = b'main.kova:1:1: error[name]: bad name\n1 error\n\nfix of x\nright\n'
        self.expected.write_bytes(output + b'exit: 1\n')
        case = self.case.rename(self.root / 'err_example')
        for fix, status in [(b'right', 'pass'), (b'wrong', 'fail')]:
            with TemporaryDirectory() as tmp, patch.object(program, 'command', side_effect=[
                    (1, output.replace(b'right', fix), b''), (0, b'', b'')]):
                row, _, message = run_cases.execute('kova', case, Path(tmp), self.root, 'ordinary', verify_lowered=True)
            self.assertEqual(row['status'], status, message)
            if status == 'fail':
                self.assertIn('+wrong', message)

    def test_program_fault_requires_a_hard_signal_or_its_marked_exit(self):
        case = run_cases.Case('kova', self.case, self.root, {'TMPDIR': str(self.root)}, [])
        marker = b'no final newline\nnative program crashed\n'

        def run(code, err):
            with patch.object(program, 'command', return_value=(code, b'', err)):
                return program.program(case, self.case, 'main', [], ['main'])

        for code, err in [(-signal.SIGSEGV, b''), (139, marker)]:
            with self.assertRaisesRegex(ValueError, '^native program crashed$'):
                run(code, err)
        with self.assertRaisesRegex(ValueError, 'run interrupted'):
            run(-signal.SIGINT, b'')
        for code, err in [(139, b'ordinary exit'), (139, marker + b'more'), (0, marker)]:
            self.assertTrue(run(code, err).endswith(f'exit: {code}\n'.encode()))

    def test_decline_requires_status_and_first_complete_blocker_line(self):
        first = b'native test blocked: first\tlabel'
        text = b'earlier diagnostics\n' + first + b'\nnative test blocked: next\tlabel\n'
        located = b'source:part.kova:21:6: native build blocked in first: cannot call this function (native build blocked)'
        missing = b'native build blocked: the installed static runtime bundle is missing'
        note = (b"note: kova checked this code but can't build it; this is a bug in kova: please report it at "
                b'https://github.com/kovalang-org/kova/issues with the source, the command and what `kova version` prints\n')
        reject = run_cases.Case.reject_blocked
        for kind, err, want in [('test', text, first), ('build', located + b'\n', located),
                                ('build', missing + b'\n' + note, missing)]:
            with self.assertRaises(run_cases.NativeDecline) as caught:
                reject(kind, 125, err)
            self.assertEqual(caught.exception.blocker, want.decode())
            reject(kind, 1, err)
        reject('run', 125, b'nothing blocked\n')
        reject('run', 125, b'native run blocked: \n')
        reject('build', 125, b'note: native build blocked in first: nope')

    def test_release_verification_reaches_test_and_build(self):
        (self.case / 'runs.txt').write_text('main\n')
        _, argv = self.sweep((0, b'1 test: 1 passed, 0 failed\n', b''), (0, b'', b''), verify_lowered=True)
        self.assertEqual([args.count('--internal-verify-lowered') for args in argv], [1, 1])

    def test_release_program_and_report(self):
        (self.case / 'tests.txt').write_text('build\n--sanitize\n')
        (self.case / 'internals.txt').write_text('std::tls\n')
        (self.case / 'runs.txt').write_text('# ignored\nmain\nmain again\n')
        self.override.write_text('# override\n1 error\nexit: 1\n')
        self.expected.write_bytes(self.expected.read_bytes() + b'\nrun: main\nexit: 0\n')
        row, argv = self.sweep((0, b'1 test: 1 passed, 0 failed\n', b''), (0, b'', b''))
        self.assertEqual(argv, [['kova', 'test', '--release', '--internals=std::tls', 'main.kova'],
                                ['kova', 'build', '--out-dir=.', '--release', self.case / 'main.kova']])
        report = self.root / 'report'
        timing = row['timing']
        test, build = timing['actions']

        def verdict(*actions, end='\n'):
            report.write_text(json.dumps(row | {'timing': dict(timing, actions=actions)}) + end)
            return check_cases.validate(report, {'example': self.case},
                                        ['release-compile cases: 1 cases, 0 failed'], 'release-compile')

        self.assertEqual(verdict(test, build), [])
        self.assertTrue(verdict(test))
        self.assertTrue(verdict(test, build, build | {'kind': 'run'}))
        self.assertTrue(verdict(test, build | {'cost': {}}))
        self.assertTrue(verdict(test, build, end=''))
        self.assertTrue(verdict(test | {'fix_rechecks': test['cost']}, build))

    def test_release_build_selection(self):
        passed = (0, b'1 test: 1 passed, 0 failed\n', b'')
        built = (0, b'', b'')
        base = self.expected.read_bytes()
        runs = self.case / 'runs.txt'
        runs.write_text('main\n')
        self.assertEqual(case_cache.warmups([self.case], 'release-compile'), set())
        for section, build in [(b'', True), (b'\nrun: main\n| error: invalid\nexit: 1\n', False),
                               (b'\nrun: main\n| failed\nexit: 1\n', True)]:
            self.expected.write_bytes(base + section)
            self.assertEqual(self.sweep(*([passed, built] if build else [passed]))[0]['status'], 'pass')
        runs.unlink()
        (self.case / 'host.c').touch()
        (self.case / 'kova.toml').touch()
        self.assertEqual(case_cache.warmups([self.case], 'release-compile'), {(True, '')})
        self.expected.write_bytes(base + b'\nlibrary: x\nexit: 1\n\nlibrary: y\nhost:\nexit: 0\n')
        self.assertEqual(self.sweep(passed)[0]['status'], 'pass')
        self.expected.write_bytes(base + b'\nlibrary: x\nhost:\nexit: 0\n')
        row, argv = self.sweep(passed, built)
        self.assertEqual(row['status'], 'pass')
        self.assertEqual(argv, [['kova', 'test', '--release', '.'],
                                ['kova', 'build', '--out-dir=.', '--release', self.case]])
        self.assertEqual(self.sweep(passed, (1, b'', b'failure'))[0]['status'], 'fail')
        row, _ = self.sweep(passed, (125, b'', b'native build blocked: reason\n'))
        self.assertEqual((row['status'], row['first_blocker']), ('decline', 'native build blocked: reason'))

    def test_release_default_failure_checks_summary_exit_and_stderr(self):
        (self.case / 'runs.txt').write_text('main\n')
        self.expected.write_bytes(b'1 error\n\nfix of x\nok\nexit: 1\n\ntest: check\nexit: 0\n')
        for code, out, err, status in [(1, b'1 error\n', b'', 'pass'), (1, b'2 errors\n', b'', 'fail'),
                                       (1, b'1 error\n', b'warning', 'fail'), (0, b'1 error\n', b'', 'fail'),
                                       (-11, b'1 error\n', b'', 'fail'),
                                       (125, b'', b':1:2: native test blocked in x: reason', 'fail'),
                                       (125, b'', b'a:1:2: native test blocked in x: reason', 'decline')]:
            self.assertEqual(self.sweep((code, out, err))[0]['status'], status)
        self.expected.write_bytes(b'1 test\nexit: 125\n')
        self.assertEqual(self.sweep((125, b'1 test\n', b''))[0]['status'], 'pass')
        self.expected.write_bytes(b'1 error\n')
        self.assertEqual(self.sweep()[0]['status'], 'fail')

    def test_release_decline_reaches_the_report_and_exit_status(self):
        report = self.root / 'report'
        argv = ['check_cases.py', sys.executable, str(self.root), '--mode=release-compile', f'--report={report}']

        def guarded(jobs, cases, run):
            self.assertEqual(cases, [self.case])
            yield self.case, (run(self.case, self.root), dict(cpu_us=1, wall_us=2))

        with (patch.object(sys, 'argv', argv), patch('resource.setrlimit'), patch.object(sys, 'stdout', io.StringIO()) as log,
              patch.object(case_watch, 'guarded', guarded), patch.object(case_cache, 'warm', return_value=self.root),
              patch.object(program, 'command', return_value=(125, b'', b'native test blocked: reason\n'))):
            self.assertEqual(check_cases.main(), 125)
        self.assertIn('release-compile cases: 1 cases, 1 failed', log.getvalue().splitlines())
        row = json.loads(report.read_text())
        self.assertEqual((row['status'], row['first_blocker']), ('decline', 'native test blocked: reason'))

    def test_release_excludes_development_and_checks_prerequisites(self):
        needs = self.case / 'needs.txt'
        needs.write_text('targets: windows-arm64\n')
        self.assertEqual(self.sweep()[0]['status'], 'not-run')
        needs.unlink()
        self.case = self.case.rename(self.root / 'dev_example')
        self.assertEqual(self.sweep()[0]['status'], 'not-run')
        (self.case / 'main.kova').unlink()
        self.assertEqual(self.sweep()[0]['status'], 'fail')

    def test_heap_census_ignores_rejections_and_documentation(self):
        base = b'0 tests: 0 passed, 0 failed\nexit: 0\n'
        for section, runs in (
                (b'\nrun: main\nstderr:\n| main.kova:1:1: error[x]: invalid\nexit: 1\n', False),
                (b'\nrun: main\nstderr:\n| error: invalid\nexit: 1\n', False),
                (b'\nrun: main\nstderr:\n| invalid\nexit: 1\n', True),
                (b'\nlibrary: foo\nhost:\nexit: 0\n', True),
                (b'\ntest: heap\n1 of 2 tests (selected): 1 passed\nexit: 0\n', True),
                (b'\ndoc:\n1 test: 1 passed, 0 failed\nexit: 0\n', False)):
            self.expected.write_bytes(base + section)
            self.assertEqual(snapshot.executable(self.case), runs, section)

    def test_checked_heap_keeps_explicit_actions_and_excluded_sections_in_order(self):
        (self.case / 'tests.txt').write_text('check\nheap dev\n--sanitize\nbuild\n--sanitize\n')
        (self.case / 'runs.txt').write_text('--sanitize main\n--internal-checked-heap main\nmain\n')
        (self.case / 'host.c').touch()
        (self.case / 'docs.txt').touch()
        wanted = self.expected.read_bytes() + (
            b'\ntest: check\nexit: 0\n\ntest: heap dev\nexit: 0\n\ntest: --sanitize\nfirst\nexit: 0\n'
            b'\ntest: build\nexit: 0\n\ntest: --sanitize\nsecond\nexit: 1\n\nrun: --sanitize main\nexit: 0\n'
            b'\nrun: --internal-checked-heap main\nexit: 0\n\nrun: main\nexit: 0\n'
            b'\nlibrary: foo\nhost:\nexit: 0\n\ndoc:\nignored\n')
        self.expected.write_bytes(wanted)
        compiler = self.root / 'compiler'
        compiler.write_text('''#!/bin/sh
case "$*" in
  'test --release --internal-checked-heap --fixes --internal-fix-times='*' main.kova')
    echo '1 test: 1 passed, 0 failed';;
  'test --internal-checked-heap main.kova') ;;
  'run --release --internal-report-run-fault --internal-checked-heap main.kova') ;;
  'run --release --internal-checked-heap --internal-report-run-fault main.kova') ;;
  *) exit 9;;
esac
''')
        compiler.chmod(0o700)
        actions = []
        env = {'TMPDIR': str(self.root)}
        mode = 'checked-heap'
        (self.root / 'ok').mkdir()
        (self.root / 'bad').mkdir()
        run_cases.Case(compiler, self.case, self.root / 'ok', env, actions, mode).run()
        keys = [('test_default', None), ('test_variant', 'heap dev'),
                ('run', '--internal-checked-heap main'), ('run', 'main')]
        self.assertEqual([check_cases.action_key(a) for a in actions], keys)
        self.assertEqual(list(run_cases.expected_actions(self.case, mode)), keys)
        self.expected.write_bytes(wanted.replace(b'\ntest: build\nexit: 0\n', b''))
        with self.assertRaisesRegex(ValueError, 'missing snapshot section'):
            run_cases.Case(compiler, self.case, self.root / 'bad', env, [], mode).run()

    @patch('case_runtime.HOST', 'linux-x86_64')
    def test_sanitized_runtime_uses_only_the_program_warmup_and_its_own_snapshot(self):
        mode = 'sanitized-runtime'
        (self.case / 'host.c').touch()
        (self.case / 'host.txt').write_text('--sanitize=thread\n')
        (self.case / 'tests.txt').write_text('heap dev\n--sanitize=thread\n--target=linux-arm64\n--target=linux-x86_64\n')
        (self.case / 'runs.txt').write_text('--sanitize main\n--internal-checked-heap main\nmain\n')
        self.assertEqual(case_cache.warmups([self.case], mode), {(False, '--sanitize')})
        self.override.write_bytes(b'# platform\nexit: 1\n')
        override = self.case / 'expected-sanitized-runtime.txt'
        override.write_bytes(b'# sanitized\n' + self.expected.read_bytes() + (
            b'\ntest: heap dev\nexit: 0\n\ntest: --sanitize=thread\nexit: 0\n'
            b'\ntest: --target=linux-arm64\nexit: 1\n\ntest: --target=linux-x86_64\nexit: 0\n'
            b'\nrun: --sanitize main\nexit: 0\n\nrun: --internal-checked-heap main\nexit: 0\n'
            b'\nrun: main\nexit: 0\n\nlibrary: foo\nhost:\nexit: 0\n'))
        compiler = self.root / 'compiler'
        compiler.write_text('''#!/bin/sh
case "$*" in
  'test --release --sanitize --fixes --internal-fix-times='*' main.kova') echo '1 test: 1 passed, 0 failed';;
  'test --release --target=linux-arm64 main.kova') exit 1;;
  'test --release --sanitize --target=linux-x86_64 main.kova') ;;
  'run --release --sanitize --internal-report-run-fault main.kova') ;;
  *) exit 9;;
esac
''')
        compiler.chmod(0o700)
        actions = []
        run_cases.Case(compiler, self.case, self.root, {'TMPDIR': str(self.root)}, actions, mode).run()
        keys = [('test_default', None), ('test_variant', '--target=linux-arm64'),
                ('test_variant', '--target=linux-x86_64'), ('run', 'main')]
        self.assertEqual([check_cases.action_key(a) for a in actions], keys)
        self.assertEqual(list(run_cases.expected_actions(self.case, mode)), keys)
        override.write_text('#   \nexit: 0\n')
        with self.assertRaisesRegex(ValueError, 'needs a # reason'):
            list(run_cases.expected_actions(self.case, mode))
        override.unlink()
        self.assertEqual(list(run_cases.expected_actions(self.case, mode)), keys[:-1])

    def test_verified_supplemental_receipts_need_the_runtime_on_every_action(self):
        (self.case / 'host.c').touch()
        (self.case / 'runs.txt').write_text('main\n')
        (self.case / 'tests.txt').write_text('--target=macos-arm64\n')
        self.expected.write_bytes(self.expected.read_bytes() + (
            b'\ntest: --target=macos-arm64\nexit: 1\n\nrun: main\nexit: 0\n\nlibrary: foo\nhost:\nexit: 0\n'))
        passed = (0, b'1 test: 1 passed, 0 failed\n', b'')
        for mode, runtime in [('checked-heap', '--internal-checked-heap'), ('sanitized-runtime', '--sanitize')]:
            work = self.root / mode
            work.mkdir()
            with patch.object(program, 'command', side_effect=[passed, (1, b'', b''), (0, b'', b'')]):
                row, actions, message = run_cases.execute('kova', self.case, work, self.root, mode, verify_lowered=True)
            self.assertEqual(message, '')
            self.assertEqual(row['class'], 'host-only')
            row['timing'] = dict(cpu_us=1, wall_us=2, actions=actions)

            def errors():
                report = work / 'report'
                report.write_text(json.dumps(row) + '\n')
                return check_cases.validate(report, {'example': self.case}, [f'{mode} cases: 1 cases, 0 failed'],
                                            mode, verify_lowered=True)

            self.assertEqual(errors(), [])
            self.assertEqual([a['kind'] for a in actions], ['test_default', 'test_variant', 'run'])
            for action in actions:
                flags = action['compiler_flags']
                if mode == 'sanitized-runtime' and action['kind'] == 'test_variant':
                    self.assertNotIn(runtime, flags)
                    flags.append(runtime)
                    self.assertTrue(errors())
                    flags.pop()
                else:
                    flags.remove(runtime)
                    self.assertTrue(errors())
                    flags.append(runtime)
            actions.pop()
            self.assertTrue(errors())

    def test_clean_run_rejects_sanitizer_reports_even_at_exit_zero(self):
        (self.case / 'runs.txt').write_text('main\n')
        self.expected.write_bytes(self.expected.read_bytes() + b'\nrun: main\nexit: 0\n')
        passed = (0, b'1 test: 1 passed, 0 failed\n', b'')
        for report, fault in (
                (b'=====\n==42==ERROR: AddressSanitizer: heap-buffer-overflow on 0x1234\n', 'heap-buffer-overflow'),
                (b'example.c:1:2: runtime error: signed integer overflow\n', 'signed integer overflow')):
            with self.subTest(fault=fault), patch('case_program.command', side_effect=[passed, (0, b'', report)]):
                with self.assertRaisesRegex(ValueError, fault):
                    run_cases.Case('kova', self.case, self.root, {'TMPDIR': str(self.root)}, [],
                                   'sanitized-runtime', verify_lowered=True).run()

    def test_sanitized_replay_requires_exact_injected_flag_and_order(self):
        compiler = self.root / 'compiler'
        compiler.write_text('''#!/bin/sh
for flags in '--release --sanitize' '--release' '--release --sanitize=thread' '--sanitize --release'; do
    echo "FAIL"
    echo "    replay: $0 test $flags --name=x"
done
''')
        compiler.chmod(0o700)
        case = run_cases.Case(compiler, self.case, self.root, {}, [], 'sanitized-runtime')
        _, out, _ = case.test('test', [], {})
        self.assertEqual(out.count(b'<kova>'), 1)
        self.assertIn(b'\n    replay: <kova> test --release --name=x\n', out)

    def test_update_publishes_only_the_checked_snapshot_and_separate_docs(self):
        reason = b'#  why this differs  \r\n'
        override = self.override
        override.write_bytes(reason + b'stale')
        self.expected.write_bytes(b'')
        (self.case / 'docs.txt').write_text('example\n')
        docs = self.case / 'expected-docs.txt'
        docs.write_bytes(b'stale')
        listing = self.case / 'expected-doc.txt'
        listing.write_bytes(b'list\n')
        staged = shutil.copytree(self.case, self.root / 'stage' / self.case.name)
        actions = []
        passed = b'1 test: 1 passed, 0 failed\n'
        output = [(0, passed, b''), (0, b'list\n', b''), (0, b'doc\n', b''), (0, b'', b'')]
        work = self.root / 'work'
        work.mkdir()
        with patch('case_program.command', side_effect=output):
            run_cases.Case('kova', staged, work, {}, actions).run(update=True)
        # A run missing from the worker's copy must not disappear from the checks.
        runs = self.case / 'runs.txt'
        runs.write_text('main\n')
        with self.assertRaisesRegex(ValueError, 'wrong ordinary actions'):
            check_cases.publish(staged, self.case, actions)
        runs.unlink()
        self.assertEqual(docs.read_bytes(), b'stale')
        self.assertEqual(override.read_bytes(), reason + b'stale')
        replace = Path.replace

        def fail_snapshot(source, dest):
            if dest == override:
                raise OSError('cannot replace snapshot')
            return replace(source, dest)

        with patch.object(Path, 'replace', fail_snapshot), self.assertRaisesRegex(OSError, 'cannot replace'):
            check_cases.publish(staged, self.case, actions)
        self.assertEqual(docs.read_bytes(), b'stale')
        self.assertEqual(override.read_bytes(), reason + b'stale')
        check_cases.publish(staged, self.case, actions)
        self.assertEqual(override.read_bytes(), reason + passed + b'exit: 0\n')
        self.assertEqual(docs.read_bytes(), b'$ kova doc example\ndoc\nexit: 0\n')
        self.assertEqual(self.expected.read_bytes(), b'')
        self.assertEqual(listing.read_bytes(), b'list\n')

    def test_update_does_not_bless_a_failed_action(self):
        self.expected.write_bytes(b'')
        (self.case / 'docs.txt').write_text('example\n')
        docs = self.case / 'expected-docs.txt'
        docs.write_bytes(b'stale')
        passed = (0, b'1 test: 1 passed, 0 failed\n', b'')
        for message, output in [
                ('valid summary', [(0, b'', b'')]),
                ('interrupted', [passed, (-15, b'partial', b'')]),
                ('formatter failed', [passed, (0, b'doc', b''), (1, b'', b'failed')])]:
            work = self.root / message
            work.mkdir()
            with self.subTest(message), patch('case_program.command', side_effect=output):
                with self.assertRaisesRegex(ValueError, message):
                    run_cases.Case('kova', self.case, work, {}, []).run(update=True)
                self.assertEqual(docs.read_bytes(), b'stale')
                self.assertEqual(self.expected.read_bytes(), b'')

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

    def test_exit_during_darwin_watch_registration(self):
        # The PID is gone from kqueue before waitpid(WNOHANG) has a status.
        with (patch('sys.platform', 'darwin'), patch.object(program, 'select') as select,
              patch.object(subprocess.Popen, 'poll', return_value=None)):
            select.kqueue.return_value.control.side_effect = ProcessLookupError()
            script = 'import sys; print("last"); sys.exit(7)'
            result = program.command([sys.executable, '-c', script], self.root, None)
        self.assertEqual(result, (7, b'last\n', b''))

    def test_an_undecided_body_fails_outside_the_snapshots(self):
        # A snapshot may hold one, where the program is wrong. Every other check runs right programs.
        step = batch.Step('check-std', 'std', 0, 1, 1, ['std/a.kova:2:1: warning[cannot-check]: x'])
        self.assertEqual(len(step.errors()), 1)

    def test_both_streams_are_pipes_and_drain_together(self):
        script = """import os, stat, sys
assert all(stat.S_ISFIFO(os.fstat(fd).st_mode) for fd in (1, 2))
sys.stderr.buffer.write(b'e' * 200000)
sys.stdout.buffer.write(b'one\\ntwo\\n')
"""
        for head, output in [(None, b'one\ntwo\n'), (1, b'one\n')]:
            result = program.command([sys.executable, '-c', script], self.root, None, head=head)
            self.assertEqual(result, (0, output, b'e' * 200000))

    def test_signal_after_line_and_terminal_restore(self):
        script = 'import signal; signal.alarm(5); print("ready", flush=True); signal.pause()'
        result = program.command([sys.executable, '-c', script], self.root, None, signals=[signal.SIGTERM])
        self.assertEqual(result, (-signal.SIGTERM, b'ready\n', b''))
        script = 'import signal; signal.alarm(5); print(input("ask: "))'
        result, mode = program.terminal([sys.executable, '-c', script], self.root, None,
                                        [('input', 'line', b'ask: ', b'yes\n')])
        self.assertEqual(result, (0, b'ask: yes\r\nyes\r\n', b''))
        self.assertEqual(mode, b'mode: as found\n')

    def test_only_stack_overflow_frame_depth_can_vary(self):
        trace = 'stderr:\n| panic: stack overflow at a:1:1\n|   in f a:1:2 × 39\n'.encode()
        for text, ok in ((trace, True), (trace.replace(b'stderr', b'stdout'), False),
                         (trace.replace(b'stack overflow', b'oops'), False)):
            self.assertEqual(snapshot.matches(text, text.replace(b'39', b'40')), ok)
        self.assertFalse(snapshot.matches(trace, trace.replace(b'39', b'1')))
        self.assertFalse(snapshot.matches(trace, trace.replace(b'1:2', b'2:1')))

    def test_asan_snapshot_keeps_fault_and_options_without_a_symbolizer(self):
        case = run_cases.Case('kova', self.case, self.root, {'TMPDIR': str(self.root)}, [])
        line = '--release --sanitize ASAN_OPTIONS=quarantine_size_mb=0 main'
        report = b'==17==ERROR: AddressSanitizer: heap-buffer-overflow on address 0x123\n'
        with patch.object(program, 'command', return_value=(1, b'', report)) as command:
            shown = program.program(case, self.case, line, *program.run_args(line), build=lambda *_: ['exe'])
            self.assertEqual(command.call_args.args[2]['ASAN_OPTIONS'], 'quarantine_size_mb=0:symbolize=0')
            self.assertEqual(shown, b'stderr:\n| AddressSanitizer: heap-buffer-overflow '
                                    b'(the rest of its report differs on each run)\nexit: 1\n')
            program.program(case, self.case, 'main', [], ['main'])
            self.assertNotIn('ASAN_OPTIONS', command.call_args.args[2])

    def test_sanitized_terminal_keeps_symbolized_frames(self):
        case = run_cases.Case('kova', self.case, self.root, {'TMPDIR': str(self.root)}, [])
        (self.case / 'input.txt').touch()
        line = '--sanitize main & tty input.txt'
        report = b'ERROR: AddressSanitizer: heap-buffer-overflow\n    #0 in main\n'
        with patch.object(program, 'terminal', return_value=((1, report, b''), b'')) as terminal:
            shown = program.program(case, self.case, line, *program.run_args(line))
            self.assertNotIn('ASAN_OPTIONS', terminal.call_args.args[2])
            self.assertIn(b'#0 in main', shown)

    def test_variants_and_bad_inputs(self):
        self.assertEqual(run_cases.variant("heap X='two words' dev --name='one two'"),
                         ('dev', ['--name=one two', '--internal-checked-heap'], {'X': 'two words'}, True))
        for line in ('heap --sanitize', "dev 'unfinished"):
            with self.assertRaises(ValueError):
                run_cases.variant(line)
        case = run_cases.Case('unused', self.case, self.root, {'TMPDIR': str(self.root)}, [])
        for line in ('X=x --release main', 'main | cat', 'main > file & kill -INT'):
            with self.assertRaises(ValueError):
                program.program(case, self.case, line, *program.run_args(line))
        for output in (b'0 tests: 0 passed, 0 failed', b'2 tests: 1 passed, 0 failed', b''):
            with self.assertRaises(ValueError):
                snapshot.check_kind('example', output)

    def test_raw_checks_share_edits_but_format_a_fresh_copy(self):
        self.case = self.case.rename(self.root / 'dev_example')
        (self.case / 'tests.txt').write_text('dev --list\ncheck --apply=fix X=one\ncheck\n')
        (self.case / 'runs.txt').write_text("main 'an arg' | head -n 1\n")
        (self.case / 'host.c').touch()
        reference = self.root / 'ref'
        (reference / self.case.name).mkdir(parents=True)
        (reference / self.case.name / 'run-eligible').write_bytes(b'1')
        scratch = self.root / 'program'
        scratch.mkdir()
        (self.case / 'testdata').mkdir()
        (self.case / 'testdata/link').symlink_to('../main.kova')
        trace = self.root / 'trace'
        calls = []

        def raw(argv, cwd, env):
            source = cwd / 'main.kova'
            calls.append((argv, source.read_bytes(), env.get('X')))
            self.assertNotIn('KOVA_SELFHOST_INVENTORY', env)
            source.write_bytes(b'edited')
            (scratch / 'empty').mkdir(mode=0o700, exist_ok=True)
            if len(calls) == 1:
                return 3, b'', b'unhandled: fixture\n'
            return (-15 if len(calls) == 2 else -34), b'\xff', b'\0'

        with patch.object(program, 'command', raw):
            check_trace.Trace('kova', self.case, self.root / 'work', {'TMPDIR': str(scratch)}, []).capture(
                trace, reference, False)
        self.assertEqual([data for _, data, _ in calls], [b'', b'edited', b'', b'edited'])
        self.assertEqual(calls[0], (['kova', 'check', '--apply=fix', 'main.kova'], b'', 'one'))
        self.assertEqual((trace / 'complete').read_text(), '8')
        self.assertEqual([(trace / str(i) / 'label').read_text() for i in range(8)], [
            'test_default', 'dev --list', 'check --apply=fix X=one', 'check', "main 'an arg' | head -n 1",
            'host', 'format check', 'format check'])
        for i in (0, 1, 4, 5):
            self.assertEqual((trace / str(i) / 'skip').read_text(), 'candidate lacks command')
        self.assertEqual(json.loads((trace / '4/argv').read_text())[-2:], ['--', 'an arg'])
        self.assertEqual(list((trace / '5/files').iterdir()), [])
        self.assertEqual((trace / '5/workspace/main.kova').read_bytes(), b'edited')
        self.assertTrue((trace / '5/scratch/empty').is_dir())
        self.assertEqual((trace / '2/exit').read_text(), '3')
        self.assertEqual((trace / '3/exit').read_text(), 'SIGTERM')
        self.assertEqual((trace / '3/stdout').read_bytes(), b'\xff')
        self.assertEqual((trace / '3/stderr').read_bytes(), b'\0')
        self.assertTrue((trace / '3/workspace/testdata/link').is_symlink())
        self.assertEqual((trace / '3/scratch/empty').stat().st_mode, trace.stat().st_mode)
        self.assertEqual((trace / '6/exit').read_text(), 'signal 34')
        self.assertEqual((self.case / 'main.kova').read_bytes(), b'')

    def test_inventory_continues_after_refusal(self):
        (self.case / 'runs.txt').write_text('main\n')
        scratch = self.root / 'program'
        scratch.mkdir()
        trace = self.root / 'trace'
        with patch.object(program, 'command', side_effect=[(3, b'', b'unhandled: fixture\n'), (0, b'', b'inventory')]) as run:
            check_trace.Trace('kova', self.case, self.root / 'work', {'TMPDIR': str(scratch)}, []).capture(
                trace, None, True)
        self.assertEqual((trace / 'complete').read_text(), '3')
        self.assertEqual((trace / 'run-eligible').read_bytes(), b'0')
        self.assertEqual((trace / '2/stderr').read_bytes(), b'inventory')
        for call, flag in zip(run.call_args_list, ('--release', '--internal-format-probe'), strict=True):
            argv, _, env = call.args
            self.assertEqual(argv, ['kova', 'check', flag, 'main.kova'])
            self.assertEqual(env['KOVA_SELFHOST_INVENTORY'], '/dev/stderr')

    def test_terminal_input_and_escapes(self):
        path = self.case / 'input'
        path.write_text(r"secret 'code: ' 'hi\x03\r'" + '\n')
        self.assertEqual(list(program.tty_steps(path))[0][1:], ('secret', b'code: ', b'hi\x03\r'))
        path.write_text(r"raw '' '\z'")
        with self.assertRaises(ValueError):
            list(program.tty_steps(path))
