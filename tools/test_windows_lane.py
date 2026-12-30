"""The Windows lane's judge, over results made here, and windows_run.py with Windows' part replaced."""

import base64
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest import mock

import windows_lane
import windows_run

RESULTS = {'ordinary': (3, b'to stdout\n', b'to stderr\n', []),
           'exact_bytes': (0xffffffff, bytes(range(256)), b'\xff\r\n\n\0', []),
           'both_full': (0, b'o' * (1 << 20), b'e' * (1 << 20), []),
           'crash': (0xc0000005, b'before\n', b'', []),
           'hang': (1, b'waiting\n', b'', ['stopped: time limit']),
           'flood': (1, b'x' * (1 << 20), b'', ['stopped: output limit']),
           'leaves_child': (0, b'started\n', b'', ['left running: 1']),
           'bad_image': (None, b'', b'', ['not started: Windows error 193']),
           'missing_dll': (0xc0000135, b'', b'', []),
           'dll_from_c': (0, b'', b'', []),
           'dll_from_kova': (0, b'', b'', []),
           'dll_host_fault': (0xc0000005, b'', b'', []),
           'dll_fault': (0xc0000005, b'', b'', []),
           'dll_panic': (0xc0000409, b'', windows_lane.DLL_PANIC, []),
           'wrong_expectation': (3, b'to stdout\n', b'to stderr\n', []),
           **{f'{suite}_{mode}': (0, printed.replace(b'N', b'12'), b'', [])
              for mode in windows_lane.MODES for suite, printed in windows_lane.suites(windows_lane.DEFAULT.name)[mode].items()},
           'archives': (0, windows_lane.checks(), b'', [])}
# The Kova programs' runs, whose results are written out here once: that a stream or a code can't pass for another.
for mode in windows_lane.MODES:
    for program, printed, panic, trace in (
            ('route', windows_lane.ROUTE, windows_lane.PANIC, windows_lane.TRACE),
            ('hello', b'hello, 42\n', windows_lane.HELLO_PANIC, windows_lane.HELLO_TRACE),
            ('tasks', windows_lane.TASKS, windows_lane.TASKS_PANIC, windows_lane.TASKS_TRACE)):
        for linker in ('lld', 'own') if program == 'hello' else ('lld', 'mingw'):
            RESULTS[f'{program}_{mode}_{linker}'] = 0, printed, b'', []
            RESULTS[f'{program}_{mode}_{linker}_panic'] = 0xc0000409, b'', panic + trace * (mode == 'development'), []
    for linker in ('lld', 'mingw'):
        for suffix, where, lines in (('deep', 'main', windows_lane.DEEP), ('deep_task', 'a task', windows_lane.DEEP_TASK)):
            RESULTS[f'tasks_{mode}_{linker}_{suffix}'] = (
                0xc0000409, b'', lines.replace(b' N\n', b' 1309\n') if mode == 'development' else windows_lane.deep(where), [])
        RESULTS[f'records_{mode}_{linker}'] = 0, windows_lane.RECORDS % 32, b'', []
        RESULTS[f'headers_{mode}_{linker}'] = 0, windows_lane.HEADERS, b'', []
        RESULTS[f'tasks_{mode}_{linker}_arguments'] = 0, b''.join(map(windows_lane.said, windows_lane.ARGUMENTS)), b'', []
    for linker in ('lld', 'own'):
        RESULTS[f'paths_{mode}_{linker}'] = 0, windows_lane.PATHS, b'', []


class Judge(unittest.TestCase):
    def judge(self, results, target='windows-x86_64'):
        with TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()) as out:
            path = Path(tmp) / 'results.jsonl'
            path.write_text(''.join(json.dumps(
                {'name': name, 'exit': code, 'stdout': base64.b64encode(stdout).decode(),
                 'stderr': base64.b64encode(stderr).decode(), 'notes': notes}) + '\n'
                for name, (code, stdout, stderr, notes) in results.items()))
            return windows_lane.judge(path, target), out.getvalue()

    def test_every_end_as_expected_passes_with_the_one_known_failure(self):
        status, text = self.judge(RESULTS)
        self.assertEqual(status, 0, text)
        self.assertIn('71 passed, 0 declined, 1 excepted, 0 failed', text)

    def test_conformance_requires_only_the_compiled_arm(self):
        output = RESULTS['conformance_release'][1]
        skip = b"process_event: left out, a child's handle is waited for itself\r\n"
        self.assertEqual([line for line in output.splitlines(keepends=True) if line.startswith(b'process_event:')], [skip])
        following = b'processes: 12 checks\r\n'
        self.assertIn(skip + following, output)
        for replacement in (following, skip + b'process_event: 12 checks\r\n' + following,
                            following + skip, skip.replace(b'process_event', b'process_events') + following):
            with self.subTest(replacement=replacement):
                changed = output.replace(skip + following, replacement)
                status, text = self.judge(RESULTS | {'conformance_release': (0, changed, b'', [])})
                self.assertEqual(status, 1)
                self.assertIn('FAIL conformance_release: ', text)

    def test_mingw_long_double_changes_the_record_on_arm64(self):
        arm = {name: (0, windows_lane.RECORDS % 16, b'', []) for name in RESULTS if name.startswith('records_')}
        status, text = self.judge(RESULTS | arm, 'windows-arm64')
        self.assertEqual(status, 0, text)
        self.assertEqual(self.judge(RESULTS, 'windows-arm64')[0], 1)

    def test_each_line_of_the_trace_counts(self):
        lines = windows_lane.TRACE.splitlines(keepends=True)
        for k, line in enumerate(lines):
            for other in ([], [line.replace(b'.kova:', b'.kova:1')]):
                trace = b''.join(lines[:k] + other + lines[k + 1:])
                with self.subTest(line=line, other=other):
                    status, text = self.judge(RESULTS | {'route_development_lld_panic': (0xc0000409, b'', windows_lane.PANIC + trace, [])})
                    self.assertEqual(status, 1)
                    self.assertIn('FAIL route_development_lld_panic: ', text)

    def test_a_changed_byte_code_or_note_fails_and_so_does_a_missing_result(self):
        for name, result in {'exact_bytes': (0xffffffff, bytes(range(256)).replace(b'\n', b'\r\n'), b'\xff\r\n\n\0', []),
                             'crash': (5, b'before\n', b'', []), 'leaves_child': (0, b'started\n', b'', []),
                             'ordinary': (None, b'', b'', ['not started: Windows error 193']),
                             'dll_fault': (0xc0000409, b'', b'', []),
                             'wrong_expectation': (3, b'to stdout', b'to stderr\n', [])}.items():
            with self.subTest(name):
                status, text = self.judge(RESULTS | {name: result})
                self.assertEqual(status, 1)
                self.assertIn(f'FAIL {name}: ', text)
        # A test of a suite that fails, or isn't there.
        for text_now in (b'faults: 12 checks\r\n', b''):
            status, text = self.judge(RESULTS | {'conformance_release': (0, RESULTS['conformance_release'][1].replace(
                b'baton: 12 checks\r\n', text_now), b'', [])})
            self.assertEqual(status, 1)
            self.assertIn('FAIL conformance_release: ', text)
        for name in RESULTS:
            with self.subTest(missing=name):
                status, text = self.judge({n: r for n, r in RESULTS.items() if n != name})
                self.assertEqual(status, 1)
                self.assertIn(f'FAIL {name}: ', text)


class Run(unittest.TestCase):
    def run_pipe(self, pipe, **wanted):
        child = mock.Mock(_handle=1, stdout=pipe, stderr=io.BytesIO())
        child.wait.return_value = 0
        with (mock.patch.object(windows_run, 'Job') as job, mock.patch.object(windows_run, 'function') as function,
              mock.patch('subprocess.Popen', return_value=child), mock.patch('subprocess.CREATE_NEW_CONSOLE', 16, create=True)):
            job.return_value.others.return_value = 0
            function.return_value.return_value = 0
            return windows_run.run('a.exe', ['a.exe'], 1, {}, '.', None, 'a', wanted)

    def test_head_closes_after_complete_lines_only(self):
        pipe = io.BytesIO(b'first\nsecond\nthird\n')
        self.assertEqual(self.run_pipe(pipe, head=2), (0, b'first\nsecond\n', b'', []))
        self.assertTrue(pipe.closed)
        self.assertEqual(self.run_pipe(io.BytesIO(b'first\npartial'), head=2)[1], b'first\n')

    def test_matching_bytes_and_exit_are_not_enough_if_a_read_or_interrupt_failed(self):
        pipe = mock.Mock()
        pipe.read.side_effect = [b'ready', OSError('lost pipe')]
        self.assertEqual(self.run_pipe(pipe), (0, b'ready', b'', ['cannot read output: lost pipe']))
        self.assertEqual(self.run_pipe(io.BytesIO(b'ready'), events=['SIGINT']),
                         (0, b'ready', b'', ['sent 0 of 1 console events']))

    def test_a_program_windows_refuses_to_start_fails_alone(self):
        def start(command, **_):
            error = OSError('refused')
            error.winerror = {('a.exe',): 193, ('b.exe', 'one'): 1260, ('c.exe',): 225}[Path(command[0]).name, *command[1:]]  # a bad image, blocked by policy, malware
            raise error

        with TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()), mock.patch.multiple(
                windows_run, platform=mock.DEFAULT, function=mock.DEFAULT, Job=mock.DEFAULT), mock.patch('subprocess.Popen', start):
            (Path(tmp) / 'folders/its').mkdir(parents=True)
            (Path(tmp) / 'runs.json').write_text(json.dumps(dict(at_once=1, runs={
                'first': dict(seconds=10, program='a.exe', arguments=[]), 'second': dict(seconds=10, program='b.exe', arguments=['one']),
                'third': dict(seconds=10, program='c.exe', arguments=[], folder='its', started_in='src', case='a_case')})))
            windows_run.main(tmp, Path(tmp) / 'results.jsonl')
            rows = [json.loads(line) for line in (Path(tmp) / 'results.jsonl').read_text().splitlines()]
        self.assertEqual([(row['name'], row['exit'], row['notes']) for row in rows],
                         [('first', None, ['not started: Windows error 193']), ('second', None, ['not started: Windows error 1260']),
                          ('third', None, ['taken by Defender: a_case'])])
