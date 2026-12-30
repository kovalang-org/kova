"""The written pass has a narrower action set than ordinary execution."""

import json
import signal
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import check_cases
import written_cases as written


class WrittenCases(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.object(written.case_files, 'HOST', 'linux-x86_64'))
        self.root = Path(self.enterContext(TemporaryDirectory()))
        self.case = self.root / 'example'
        self.case.mkdir()
        (self.case / 'main.kova').touch()
        self.work = self.root / 'work'
        self.work.mkdir()

    def fixture(self, *sections):
        (self.case / 'runs.txt').write_text(''.join(line + '\n' for line, _ in sections))
        (self.case / 'expected.txt').write_text('exit: 0\n' + ''.join(
            f'\nrun: {line}\n{output}' for line, output in sections))

    def test_ordered_repeated_actions_and_skips(self):
        self.fixture(('main', 'exit: 0\n'), ('--sanitize main', 'exit: 0\n'),
                     ('main', 'stdout:\n| second\nexit: 0\n'), ('main', 'stderr:\n| error: rejected\nexit: 1\n'))
        with patch('case_program.program', side_effect=[b'exit: 0\n', b'stdout:\n| second\nexit: 0\n']):
            row, actions, message = written.run('unused', self.case, self.work, self.root)
        self.assertEqual(message, '')
        self.assertEqual([a['variant'] for a in actions], ['main', 'main'])
        counts = row['written_static']['actions']
        self.assertEqual((counts['passed'], counts['skipped']), (2, 2))
        counts['musl'] = 2
        row['timing'] = dict(cpu_us=5, wall_us=6, actions=actions)
        report = self.root / 'report'
        lines = ['written-static cases: 1 cases, 0 failed', *written.summary([row['written_static']])]

        def verdict():
            report.write_text(json.dumps(row) + '\n')
            return check_cases.validate(report, {'example': self.case}, lines, 'written-static')

        self.assertEqual(verdict(), [])
        counts['musl'] = 1
        self.assertTrue(verdict())
        counts['musl'] = 2
        actions.pop()
        self.assertTrue(verdict())

    def test_windows_reuses_only_matching_builds_not_runs(self):
        lines = ['main first', '--internal-checked-heap main second', 'CC=other main third', 'main last']
        self.fixture(*[(line, f'exit: {i}\n') for i, line in enumerate(lines)])
        builds, runs = [], []

        def command(argv, cwd, env, **kwargs):
            if argv[0] == 'kova':
                product = Path(argv[2].removeprefix('--out-dir=')) / 'main.exe'
                product.touch()
                builds.append(str(product))
                return 0, b'', b''
            runs.append(argv[-2:])
            return len(runs) - 1, b'', b''

        with patch.dict('os.environ', KOVA_INTERNAL_RUNNER='relay'), patch('case_program.command', command):
            row, _, message = written.run('kova', self.case, self.work, self.root, 'windows-x86_64')
        self.assertEqual(row['status'], 'pass', message)
        first, heap, cc = builds
        self.assertEqual(runs, [[first, 'first'], [heap, 'second'], [cc, 'third'], [first, 'last']])

    def test_reuse_requires_unchanged_inputs_and_products(self):
        self.fixture(*[('main ' + arg, 'stderr:\n| warning\nexit: 0\n')
                       for arg in ('keep', 'edit', 'replace', 'delete', 'last')])
        builds = []
        compiler = self.root / 'compiler'
        compiler.write_text("""#!/bin/sh
file=${2#--out-dir=}/main
cat > "$file" <<'END'
#!/bin/sh
case $1 in
    edit) echo changed > main.kova;;
    replace) mv "$0" "$0.old"; touch "$0";;
    delete) rm "$0";;
esac
END
chmod +x "$file"
echo warning >&2
""")
        compiler.chmod(0o755)
        with patch('written_cases.link', side_effect=lambda path: builds.append(path) or 'musl'):
            row, _, message = written.run(str(compiler), self.case, self.work, self.root)
        self.assertEqual(row['status'], 'pass', message)
        self.assertEqual(len(builds), 4)

    def test_cache_case_retries_every_build_including_failures(self):
        self.fixture(*[('KOVA_CACHE_MIB=1 main', 'exit: 0\n')] * 3)
        builds = []

        def command(argv, cwd, env, **kwargs):
            if argv[0] == 'kova':
                builds.append(argv)
                if len(builds) > 1:
                    return 1, b'', b'broken rebuild'
                (Path(argv[2].removeprefix('--out-dir=')) / 'main').touch()
            return 0, b'', b''

        with patch('case_program.command', command), patch('written_cases.link', return_value='musl'):
            row, _, message = written.run('kova', self.case, self.work, self.root)
        self.assertEqual(row['status'], 'fail', message)
        self.assertEqual(message.count('broken rebuild'), 2)

    def test_verified_written_program_requires_static_build_and_execution(self):
        self.fixture(('main', 'exit: 7\n'), ('main', 'exit: 7\n'))

        def command(argv, cwd, env, **kwargs):
            if argv[0] == 'kova':
                self.assertFalse(hasattr(self, 'product'))
                self.assertEqual(argv[1:3], ['build', '--internal-verify-lowered'])
                self.product = Path(argv[3].removeprefix('--out-dir=')) / 'main'
                self.product.touch()
                return 0, b'', b''
            self.assertEqual(argv[-2:], [str(self.product), 'main'])
            return 7, b'', b''

        with patch('case_program.command', command), patch('written_cases.link', return_value='musl'):
            row, actions, message = written.run('kova', self.case, self.work, self.root, verify_lowered=True)
        self.assertEqual(message, '')
        row['timing'] = dict(cpu_us=1, wall_us=2, actions=actions)

        def errors():
            report = self.root / 'report'
            report.write_text(json.dumps(row) + '\n')
            lines = ['written-static cases: 1 cases, 0 failed', *written.summary([row['written_static']])]
            return check_cases.validate(report, {'example': self.case}, lines, 'written-static', verify_lowered=True)

        self.assertEqual(errors(), [])
        first, action = actions
        for field in ('compiler_flags', 'exit', 'link'):
            value = action.pop(field)
            self.assertTrue(errors(), field)
            action[field] = value
        for flag in ('--sanitize', '--internal-checked-heap', '--target=linux-arm64'):
            action['compiler_flags'].append(flag)
            self.assertTrue(errors(), flag)
            action['compiler_flags'].pop()
        first['link'] = action['link'] = 'glibc_linked'
        row['written_static']['actions'].update(musl=0, glibc_linked=2)
        self.assertIn('unexpected dynamic executable', errors()[0])
        src = self.case / 'src'
        src.mkdir()
        (self.case / 'main.kova').rename(src / 'main.kova')
        manifest = self.case / 'kova.toml'
        manifest.write_text('name = "example"\n')
        (self.case / 'c.h').touch()
        self.assertIn('unexpected dynamic executable', errors()[0])
        test = src / 'main.test.kova'
        test.write_text('import c\n')
        self.assertIn('unexpected dynamic executable', errors()[0])
        module = src / 'link.kova'
        module.write_text('import c\n')
        self.assertEqual(errors(), [])
        first['link'] = action['link'] = 'musl'
        row['written_static']['actions'].update(musl=2, glibc_linked=0)
        self.assertIn('unexpected static executable', errors()[0])
        module.unlink()
        self.assertEqual(errors(), [])
        manifest.write_text('[c]\nsources = ["constructor.c"]\n')
        self.assertIn('unexpected static executable', errors()[0])

    def test_decline_leaves_missing_scratch_input_unrun_but_attempts_next_build(self):
        self.fixture(('producer', 'exit: 0\n'), ('consumer < $TMPDIR/missing', 'exit: 0\n'), ('another', 'exit: 0\n'))
        with patch('case_program.command', side_effect=[(125, b'', b'native build blocked: first\n'),
                                                       (125, b'', b'native build blocked: second\n')]):
            row, actions, message = written.run('unused', self.case, self.work, self.root)
        self.assertEqual(message, '')
        self.assertEqual(row['status'], 'decline')
        self.assertEqual(row['first_blocker'], 'first')
        self.assertEqual(row['blockers'], ['first', 'second'])
        self.assertEqual(len(actions), 3)
        counts = row['written_static']['actions']
        self.assertEqual((counts['declined'], counts['skipped']), (2, 1))

    def test_decline_does_not_excuse_missing_output_directory(self):
        self.fixture(('producer', 'exit: 0\n'), ('consumer < main.kova > $TMPDIR/missing/out', 'exit: 0\n'))
        with patch('case_program.command', return_value=(125, b'', b'native build blocked: first\n')):
            row, _, message = written.run('unused', self.case, self.work, self.root)
        self.assertEqual(row['status'], 'fail')
        self.assertIn('missing/out', message)

    def test_scripted_signal_and_program_signal_have_different_statuses(self):
        self.fixture(('main & kill -TERM', 'stdout:\n| ready\nexit: SIGTERM\n'), ('main', 'exit: 143\n'))
        commands = [(-signal.SIGTERM, b'ready\n', b''), (-signal.SIGTERM, b'', b'')]
        with (patch.object(written.Written, 'build_program', return_value=['main']),
              patch('case_program.command', side_effect=commands)):
            row, _, message = written.run('unused', self.case, self.work, self.root)
        self.assertEqual(row['status'], 'pass', message)

    def test_windows_redirects_go_to_the_program_not_the_relay(self):
        self.fixture(('main & kill -INT & kill -TERM', 'exit: 0\n'), ('main | head -n 2', 'exit: 0\n'),
                     ('main < $TMPDIR/out', 'exit: 0\n'))
        with (patch.object(written.Written, 'build_program', return_value=['main']),
              patch('case_program.command', return_value=(0, b'', b'')) as ran):
            row, _, message = written.run('unused', self.case, self.work, self.root, 'windows-x86_64')
        self.assertEqual(row['status'], 'pass', message)
        self.assertEqual([json.loads(call.args[2]['KOVA_INTERNAL_REDIRECTS']) for call in ran.call_args_list],
                         [{'events': ['SIGINT', 'SIGTERM']}, {'head': 2}, {'input_file': 'out'}])
        self.assertFalse(any(call.kwargs for call in ran.call_args_list))

    def test_a_windows_abort_after_a_prompt_is_not_the_scripted_interrupt(self):
        self.fixture(('main & kill -INT', 'stdout:\n| ready\nexit: SIGINT\n'))
        with (patch.object(written.Written, 'build_program', return_value=['main']),
              patch('case_program.command', return_value=(-signal.SIGABRT, b'ready\n', b''))):
            row, _, message = written.run('unused', self.case, self.work, self.root, 'windows-x86_64')
        self.assertEqual(row['status'], 'fail', message)

    def test_a_crash_or_wrong_result_is_not_a_decline(self):
        self.fixture(('main', 'exit: 0\n'))
        for code, output in ((-signal.SIGSEGV, b''), (0, b'wrong\n')):
            work = self.root / str(code)
            work.mkdir()
            with (patch.object(written.Written, 'build_program', return_value=['main']),
                  patch('case_program.command', return_value=(code, output, b''))):
                row, _, message = written.run('unused', self.case, work, self.root, 'browser-wasm')
            self.assertEqual(row['status'], 'fail', message)

    def test_unmarked_125_is_a_failed_build(self):
        self.fixture(('main', 'exit: 125\n'))
        with patch('case_program.command', return_value=(125, b'', b'native build blocked: \n')):
            row, _, message = written.run('unused', self.case, self.work, self.root)
        self.assertIn('build failed', message)
        self.assertEqual(row['status'], 'fail')

    def test_a_page_runs_tests_that_differ_only_by_their_c_compiler_once(self):
        section = b'1 test: 1 passed, 0 failed\nexit: 0\n'
        lines = ['CC=gcc', 'dev CC=gcc', 'dev CC=clang', 'dev CC=clang --seed=7']
        (self.case / 'tests.txt').write_text('\n'.join(lines))
        text = section + b''.join(f'\ntest: {line}\n'.encode() + section for line in lines)

        def ran(target):
            return [line for line, *_, wanted in written.target_tests(self.case, text, target) if wanted is not None]

        self.assertEqual(ran('linux-arm64'), [None, *lines])
        self.assertEqual(ran('browser-wasm'), [None, 'dev CC=gcc', 'dev CC=clang --seed=7'])

    def test_target_tests_and_skips_are_accounted_for_before_the_verdict(self):
        output = b'1 test: 1 passed, 0 failed\n'
        section = output + b'exit: 0\n'
        lines = ['check', 'build', 'dev --seed=7', '--sanitize', 'dev --seed=7']
        (self.case / 'needs.txt').write_text('targets: linux-arm64\n')
        (self.case / 'tests.txt').write_text('\n'.join(lines))
        (self.case / 'expected.txt').write_bytes(section + b''.join(
            f'\ntest: {line}\n'.encode() + section for line in lines))
        with patch('case_program.command', return_value=(0, output, b'')) as command:
            row, actions, message = written.run('kova', self.case, self.work, self.root, 'linux-arm64')
        self.assertEqual(row['status'], 'pass', message)
        self.assertEqual([call.args[0][:5] for call in command.call_args_list], [
            ['kova', 'test', '--release', '--fixes', '--target=linux-arm64'],
            *[['kova', 'test', '--seed=7', '--target=linux-arm64', 'main.kova']] * 2])
        self.assertEqual(row['written_static']['actions']['skipped'], 1)
        report = self.root / 'report'
        row['timing'] = dict(cpu_us=1, wall_us=2, actions=actions)
        summary = ['linux-arm64 cases: 1 cases, 0 failed', *written.summary([row['written_static']], 'linux-arm64')]

        def errors():
            report.write_text(json.dumps(row) + '\n')
            return check_cases.validate(report, {'example': self.case}, summary, 'written-static', 'linux-arm64')

        self.assertEqual(errors(), [])
        total = summary.pop(0)
        self.assertTrue(errors())
        summary.insert(0, total)
        actions.pop()
        self.assertTrue(errors())

    def test_only_the_first_error_can_excuse_a_target_refusal(self):
        gap = b"c.h:1:1: error[c-header]: 'header.h' not found\n"
        for error in gap, b'x.kova:1:1: error[target-lacks]: x\n', b'x.kova:1:1: error[not-built]: x\n':
            with self.assertRaises(written.Decline):
                written.target_refusal(1, b'warning: x\n' + error)
        written.target_refusal(1, b'error[type-mismatch]: x\n' + gap)
        written.target_refusal(1, b'error[type-mismatch]: see ' + gap)
        written.target_refusal(1, b'error: invalid build\n' + gap)
        written.target_refusal(134, gap)

    def test_a_browser_decline_keeps_later_errors_for_the_missing_sdk_check(self):
        self.fixture(('main', 'exit: 0\n'))
        gap = b'error[target-lacks]: no files'
        mistake = b'main.kova:2:5: error[type-mismatch]: x'
        with patch('case_program.command', return_value=(1, b'', gap + b'\n' + mistake)):
            row, _, message = written.run('kova', self.case, self.work, self.root, 'browser-wasm')
        self.assertEqual(row['status'], 'decline', message)
        self.assertEqual(row['blockers'], [gap.decode()])
        self.assertEqual(row['later_errors'], [mistake.decode()])

    def test_windows_build_failure_is_not_an_absent_case(self):
        self.fixture(('main', 'exit: 0\n'))
        for target in ('windows-x86_64', 'windows-arm64'):
            for code, error in [(1, b'error[manifest]: bad input'), (0, b'error: build failed'), (0, b'')]:
                with TemporaryDirectory() as work, patch('case_program.command', return_value=(code, b'', error)):
                    row, _, message = written.run('kova', self.case, Path(work), self.root, target)
                    self.assertEqual(row['status'], 'fail', message)

    def test_target_program_strips_only_a_matching_final_emulator_note(self):
        note = b'qemu: uncaught target signal 6 (Aborted) - core dumped\n'
        self.fixture(('main', 'exit: 134\n'), ('main', 'exit: 143\n'))
        with (patch.object(written.Written, 'build_program', return_value=['main']),
              patch('case_program.command', side_effect=[(-6, b'', note), (-15, b'', note)])):
            row, actions, message = written.run('unused', self.case, self.work, self.root, 'linux-arm64')
        self.assertEqual(row['status'], 'fail')
        self.assertEqual(row['written_static']['actions']['passed'], 1)
        self.assertIn('qemu: uncaught target signal 6', message)
        keys = [check_cases.action_key(a) for a in actions]
        written.validate(self.case, row, False, keys, 'linux-arm64')
        with self.assertRaises(ValueError):
            written.validate(self.case, row, False, keys[:-1], 'linux-arm64')

    def test_native_target_keeps_repeats_sanitizers_and_each_host(self):
        target = 'linux-arm64'
        flags = ['--sanitize', '--sanitize=thread']
        output = b'1 test: 1 passed, 0 failed\n'
        section = output + b'exit: 0\n'
        hosts = [b'\nlibrary: a\nhost:\nexit: 0\n', b'\nlibrary: b\nhost:\nexit: 0\n']
        (self.case / 'host.c').touch()
        (self.case / 'host.txt').write_text('\n'.join(flags))
        (self.case / 'tests.txt').write_text('--sanitize\n--sanitize\n')
        (self.case / 'runs.txt').write_text('--sanitize=thread main\n' * 2)
        (self.case / 'expected.txt').write_bytes(
            section + (b'\ntest: --sanitize\n' + section) * 2
            + b'\nrun: --sanitize=thread main\nexit: 143\n' * 2 + b''.join(hosts))

        def command(argv, cwd, env, **kwargs):
            if argv[0] == 'kova':
                self.assertIn('--target=linux-arm64', argv)
                if argv[1] == 'test':
                    return 0, output, b''
                self.assertIn('--sanitize=thread', argv)
                (Path(argv[2].removeprefix('--out-dir=')) / 'main').touch()
                return 0, b'', b''
            self.assertEqual(argv[-3], '')  # No relay or runner; no x86 ELF check.
            return -signal.SIGTERM, b'', b''

        with (patch.object(written.case_files, 'HOST', target), patch('case_program.command', command),
              patch('case_program.host', side_effect=hosts) as host):
            row, actions, message = written.run('kova', self.case, self.work, self.root, target)
            self.assertEqual(row['status'], 'pass', message)
            self.assertEqual(row['written_static']['actions']['passed'], 6)
            self.assertEqual([call.args[-1] for call in host.call_args_list], flags)
            keys = [check_cases.action_key(a) for a in actions]
            self.assertEqual(keys, [('test_default', None)] + [('test_variant', '--sanitize')] * 2
                             + [('run', '--sanitize=thread main')] * 2 + [('host', None), ('host', flags[1])])
            written.validate(self.case, row, False, keys, target)
            for i in range(len(keys)):
                with self.assertRaises(ValueError):
                    written.validate(self.case, row, False, keys[:i] + keys[i + 1:], target)

    def test_native_replay_omits_the_host_target(self):
        output = b'FAIL  example\n    replay: /bin/kova test --release main.kova\n1 test: 0 passed, 1 failed\n'
        (self.case / 'expected.txt').write_bytes(output.replace(b'/bin/kova', b'<kova>') + b'exit: 1\n')
        with (patch.object(written.case_files, 'HOST', 'linux-arm64'),
              patch('case_program.command', return_value=(1, output, b''))):
            row, _, message = written.run('/bin/kova', self.case, self.work, self.root, 'linux-arm64')
        self.assertEqual(row['status'], 'pass', message)

    def test_declined_test_cannot_excuse_a_missing_run_input(self):
        self.fixture(('consumer < $TMPDIR/missing', 'exit: 0\n'))
        expected = self.case / 'expected.txt'
        expected.write_bytes(b'1 test: 1 passed, 0 failed\n' + expected.read_bytes())
        with (patch.object(written.case_files, 'HOST', 'linux-arm64'),
              patch('case_program.command', return_value=(1, b'', b'error[target-limit]: unsupported\n'))):
            row, _, message = written.run('kova', self.case, self.work, self.root, 'linux-arm64')
        self.assertEqual(row['status'], 'fail', message)
        self.assertEqual(row['first_blocker'], 'error[target-limit]: unsupported')
        self.assertIn('missing', message)

    def test_a_threads_only_target_expects_no_io_note(self):
        note = b'note[threaded-io]: a blocking call\n  main.kova:1:1\n'
        output = b'1 test: 1 passed, 0 failed\n'
        (self.case / 'io-note.txt').touch()
        (self.case / 'expected.txt').write_bytes(note + output + b'exit: 0\n')
        for target, shown in [('linux-arm64', note + output), ('macos-arm64', output)]:
            for actual, status in [(shown, 'pass'), (output if shown != output else note + output, 'fail')]:
                with (self.subTest(target=target, status=status), TemporaryDirectory() as work,
                      patch.object(written.case_files, 'HOST', target),
                      patch('case_program.command', return_value=(0, actual, b''))):
                    row, actions, message = written.run('kova', self.case, Path(work), self.root, target)
                    self.assertEqual(row['status'], status, message)
                    if status == 'pass':
                        written.validate(self.case, row, False, [check_cases.action_key(a) for a in actions], target)

    def test_empty_success_is_not_evidence_of_a_device_launch(self):
        self.fixture(('main', 'exit: 0\n'))

        def command(argv, cwd, env, **kwargs):
            if argv[0] == 'kova':
                (Path(argv[2].removeprefix('--out-dir=')) / 'main').touch()
            return 0, b'', b''

        for target in ('android-arm64', 'ios-arm64'):
            with (self.subTest(target=target), TemporaryDirectory() as work,
                  patch.dict('os.environ', KOVA_INTERNAL_RUNNER='true'), patch('case_program.command', command),
                  self.assertRaisesRegex(RuntimeError, 'expected 1 device exits')):
                written.run('kova', self.case, Path(work), self.root, target)

    def test_cross_target_runs_through_its_runner(self):
        self.fixture(('main', 'exit: 0\n'))
        for target, runner, launch in (
                ('linux-arm64', 'qemu-aarch64-static', ['kova', 'kova', '--internal-exec-qemu', 'qemu-aarch64-static', '-0', 'main']),
                ('browser-wasm', 'node --flag /tools/wasm_run.mjs', ['node', 'node', '--flag', '/tools/wasm_run.mjs'])):

            def command(argv, cwd, env, **kwargs):
                if argv[0] == 'kova':
                    # A page has more files than its program.
                    names = ['app.js', 'app.wasm'] if target == 'browser-wasm' else ['main']
                    for name in names:
                        product = Path(argv[2].removeprefix('--out-dir=')) / name
                        product.touch()
                    launch.append(str(product))
                else:
                    self.assertEqual(argv[-len(launch):], launch)
                return 0, b'', b''

            with (self.subTest(target=target), TemporaryDirectory() as work, patch.dict('os.environ', KOVA_INTERNAL_RUNNER=runner),
                  patch('case_program.command', command)):
                row, _, message = written.run('kova', self.case, Path(work), self.root, target)
                self.assertEqual(row['status'], 'pass', message)
