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
           'wrong_expectation': (3, b'to stdout\n', b'to stderr\n', []),
           **{f'archives_{linker}': (0, windows_lane.checks(), b'', []) for linker in windows_lane.LINKERS}}
# The Kova programs' runs, whose results are written out here once: that a stream or a code can't pass for another.
for mode in windows_lane.MODES:
    for linker in windows_lane.LINKERS:
        for program, printed, panic, trace in (
                ('route', windows_lane.ROUTE, windows_lane.PANIC, windows_lane.TRACE),
                ('hello', b'hello, 42\n', windows_lane.HELLO_PANIC, windows_lane.HELLO_TRACE),
                ('tasks', windows_lane.TASKS, windows_lane.TASKS_PANIC, windows_lane.TASKS_TRACE)):
            RESULTS[f'{program}_{mode}_{linker}'] = 0, printed, b'', []
            RESULTS[f'{program}_{mode}_{linker}_panic'] = 0xc0000409, b'', panic + trace * (mode == 'development'), []
        RESULTS[f'records_{mode}_{linker}'] = 0, windows_lane.RECORDS, b'', []
        RESULTS[f'tasks_{mode}_{linker}_arguments'] = 0, b''.join(map(windows_lane.said, windows_lane.ARGUMENTS)), b'', []


class Judge(unittest.TestCase):
    def judge(self, results):
        with TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()) as out:
            path = Path(tmp) / 'results.jsonl'
            path.write_text(''.join(json.dumps(
                {'name': name, 'exit': code, 'stdout': base64.b64encode(stdout).decode(),
                 'stderr': base64.b64encode(stderr).decode(), 'notes': notes}) + '\n'
                for name, (code, stdout, stderr, notes) in results.items()))
            return windows_lane.judge(path), out.getvalue()

    def test_every_end_as_expected_passes_with_the_one_known_failure(self):
        status, text = self.judge(RESULTS)
        self.assertEqual(status, 0, text)
        self.assertIn('43 passed (0 beyond the ratchet), 0 not yet, 1 failed (1 known)', text)

    def test_each_line_of_the_trace_counts(self):
        lines = windows_lane.TRACE.splitlines(keepends=True)
        for k, line in enumerate(lines):
            for other in ([], [line.replace(b'.kova:', b'.kova:1')]):
                trace = b''.join(lines[:k] + other + lines[k + 1:])
                with self.subTest(line=line, other=other):
                    status, text = self.judge(RESULTS | {'route_development_own_panic': (0xc0000409, b'', windows_lane.PANIC + trace, [])})
                    self.assertEqual(status, 1)
                    self.assertIn('FAIL route_development_own_panic: ', text)

    def test_a_changed_byte_code_or_note_fails_and_so_does_a_missing_result(self):
        for name, result in {'exact_bytes': (0xffffffff, bytes(range(256)).replace(b'\n', b'\r\n'), b'\xff\r\n\n\0', []),
                             'crash': (5, b'before\n', b'', []), 'leaves_child': (0, b'started\n', b'', []),
                             'ordinary': (None, b'', b'', ['not started: Windows error 193']),
                             'wrong_expectation': (3, b'to stdout', b'to stderr\n', [])}.items():
            with self.subTest(name):
                status, text = self.judge(RESULTS | {name: result})
                self.assertEqual(status, 1)
                self.assertIn(f'FAIL {name}: ', text)
        for name in RESULTS:
            with self.subTest(missing=name):
                status, text = self.judge({n: r for n, r in RESULTS.items() if n != name})
                self.assertEqual(status, 1)
                self.assertIn(f'FAIL {name}: ', text)


class Run(unittest.TestCase):
    def test_a_program_windows_refuses_to_start_fails_alone(self):
        def start(command, **_):
            error = OSError('refused')
            error.winerror = {('a.exe',): 193, ('b.exe', 'one'): 1260}[command[0].name, *command[1:]]  # a bad image, blocked by policy
            raise error

        with TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()), mock.patch.multiple(
                windows_run, platform=mock.DEFAULT, function=mock.DEFAULT, Job=mock.DEFAULT), mock.patch('subprocess.Popen', start):
            (Path(tmp) / 'runs.json').write_text(json.dumps({'first': ['a.exe'], 'second': ['b.exe', 'one']}))
            windows_run.main(tmp, Path(tmp) / 'results.jsonl')
            rows = [json.loads(line) for line in (Path(tmp) / 'results.jsonl').read_text().splitlines()]
        self.assertEqual([(row['name'], row['exit'], row['notes']) for row in rows],
                         [('first', None, ['not started: Windows error 193']), ('second', None, ['not started: Windows error 1260'])])
