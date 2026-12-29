"""windows_relay.py between the two passes of the cases, with what Windows would write made here."""

import base64
from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import build_windows
import windows_cases
import windows_run
import target_cases  # puts tools/gate on the path
import case_snapshot

RELAY = Path(__file__).with_name('windows_relay.py')


class Relay(unittest.TestCase):
    def setUp(self):
        folder = TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.store = Path(folder.name).resolve()
        for part in ('programs', 'folders', 'noted', 'results', 'missing', 'one/case/testdata', 'two/case/testdata'):
            (self.store / part).mkdir(parents=True)
        for place in ('one', 'two'):
            (self.store / place / 'case/expected.txt').touch()
        (self.store / 'environment').write_text(json.dumps(dict(os.environ)))

    def relay(self, what, name, *arguments, program=b'MZ', place='one', stdin=subprocess.DEVNULL, **env):
        """Each pass has a directory of its own for the program and for the case's files."""
        path = self.store / place / name
        path.write_bytes(program)
        case = path.parent / 'case'
        (case / 'testdata/list').write_text('of the case')
        return subprocess.run([sys.executable, RELAY, what, self.store, path, *(a.replace('$TMPDIR', str(path.parent)) for a in arguments)],
                              cwd=case, stdin=stdin, env=os.environ | {'TMPDIR': str(path.parent)} | env, capture_output=True)

    def noted(self):
        return {path.name: json.loads(path.read_text()) for path in (self.store / 'noted').iterdir()}

    def ran(self, code=0, stdout=b'', stderr=b'', note=None, notes=()):
        """Every run noted so far ended like this."""
        for key in self.noted():
            (self.store / 'results' / key).write_text(json.dumps(dict(
                name=key, exit=code, stdout=base64.b64encode(stdout).decode(), stderr=base64.b64encode(stderr).decode(),
                note=note and base64.b64encode(note).decode(), notes=list(notes))))

    def test_a_run_is_noted_once_and_answered_from_another_directory(self):
        for _ in range(2):
            ended = self.relay('note', 'greet.exe', '$TMPDIR/list', 'two words', WHO='you')
            self.assertEqual((ended.returncode, ended.stdout, ended.stderr), (0, b'', b''))
        (run,) = self.noted().values()
        self.assertEqual((run['name'], run['arguments'], run['environment'], run['note']),
                         ('greet', ['$TMPDIR/list', 'two words'], {'WHO': 'you'}, False))
        self.assertEqual((self.store / 'programs' / run['program']).read_bytes(), b'MZ')
        self.assertEqual((run['started_in'], (self.store / 'folders' / run['folder'] / 'testdata/list').read_text()), ('case', 'of the case'))
        self.ran(3, b'out\r\n\0', b'err')
        ended = self.relay('answer', 'greet.exe', '$TMPDIR/list', 'two words', place='two', WHO='you')
        self.assertEqual((ended.returncode, ended.stdout, ended.stderr), (3, b'out\r\n\0', b'err'))

    def test_another_program_argument_or_variable_has_no_answer(self):
        self.relay('note', 'greet.exe', 'one', WHO='you')
        self.ran()
        for change in (dict(program=b'MZ2'), dict(WHO='me')):
            self.assertEqual(self.relay('answer', 'greet.exe', 'one', **{'WHO': 'you'} | change).returncode, 70)
        self.assertEqual(self.relay('answer', 'greet.exe', 'two', WHO='you').returncode, 70)
        (self.store / 'one/case/extra').touch()
        self.assertEqual(self.relay('answer', 'greet.exe', 'one', WHO='you').returncode, 70)
        self.assertEqual(len(list((self.store / 'missing').iterdir())), 4)

    def test_a_crash_is_a_signal_and_a_stop_is_none(self):
        self.relay('note', 'greet.exe')
        for code, end in ((0xc0000409, -signal.SIGABRT), (0xc0000005, -signal.SIGSEGV), (0xc00000fd, -signal.SIGSEGV),
                          (0xc0000135, 70), (255, 255)):
            self.ran(code)
            self.assertEqual(self.relay('answer', 'greet.exe').returncode, end)
        for note in ('stopped: time limit', 'stopped: output limit', 'left running: 1'):
            self.ran(0, notes=[note])
            ended = self.relay('answer', 'greet.exe')
            self.assertEqual((ended.returncode, ended.stderr), (70, f'on Windows: {note}\n'.encode()))
        self.ran(None, notes=['not started: Windows error 193'])
        self.assertEqual(self.relay('answer', 'greet.exe').returncode, 70)

    def test_a_test_with_neither_note_nor_testdata_is_taken_as_it_is(self):
        self.assertEqual(self.relay('note', 'tests', '4', '99', '', '').returncode, 0)
        (run,) = self.noted().values()
        self.assertEqual((run['arguments'], run['note']), (['4', '99', '', ''], False))

    def test_testdata_links_and_redirects_are_part_of_the_run(self):
        link = self.store / 'one/case/testdata/alias'
        link.symlink_to('list')
        self.relay('note', 'greet.exe', KOVA_INTERNAL_REDIRECTS='{"head": 2}')
        (run,) = self.noted().values()
        self.assertEqual(run['links'], {'testdata/alias': ['list', False]})
        self.assertEqual(run['head'], 2)
        self.assertEqual(run['environment'], {})
        self.ran()
        self.assertEqual(self.relay('answer', 'greet.exe').returncode, 70)
        link.unlink()
        self.assertEqual(self.relay('answer', 'greet.exe', KOVA_INTERNAL_REDIRECTS='{"head": 2}').returncode, 70)

    def test_a_file_for_standard_input_goes_with_the_run(self):
        with open(self.store / 'environment', 'rb') as f:
            self.relay('note', 'greet.exe', stdin=f)
            (run,) = self.noted().values()
            self.assertEqual(base64.b64decode(run['stdin']), (self.store / 'environment').read_bytes())
            self.ran(3)
            f.seek(0)
            self.assertEqual(self.relay('answer', 'greet.exe', stdin=f).returncode, 3)
        self.assertEqual(self.relay('answer', 'greet.exe').returncode, 70)

    def test_a_tests_panic_note_goes_where_the_command_waits_for_it(self):
        self.relay('note', 'tests.exe', '4', '99', '$TMPDIR/note', '$TMPDIR/case/testdata')
        (run,) = self.noted().values()
        self.assertEqual((run['arguments'], run['note']), (['4', '99', '', 'testdata'], True))
        self.ran(0xc0000409, note=b'division by zero')
        self.relay('answer', 'tests.exe', '4', '99', '$TMPDIR/note', '$TMPDIR/case/testdata', place='two')
        self.assertEqual((self.store / 'two/note').read_bytes(), b'division by zero')


class Rows(unittest.TestCase):
    def test_an_input_waits_for_its_writer_without_sharing_unrelated_workspaces(self):
        def run(program, command, seconds, environment, folder, stdin, case, wanted):
            temp = Path(environment['TMPDIR'])
            if stdin:
                self.assertEqual(stdin.read(), b'written')
            else:
                with (temp / 'out').open('xb') as file:
                    file.write(b'written')
            return 0, b'', b'', []

        with TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()):
            root = Path(tmp)
            (root / 'folders/work').mkdir(parents=True)
            base = dict(program='one.exe', arguments=[], seconds=5, case='one', folder='work', started_in='one')
            runs = dict(reader=dict(base, input_file='out'), writer=base, a=dict(base, case='two'), b=dict(base, case='two'))
            (root / 'runs.json').write_text(json.dumps(dict(runs=runs, at_once=2)))
            with patch.object(windows_run, 'function'), patch.object(windows_run, 'run', run):
                windows_run.main(root, root / 'results')
            self.assertEqual(len((root / 'results').read_text().splitlines()), 4)

    def test_pass_logs_cases_from_half_the_cpu_budget(self):
        compiler = SimpleNamespace(kova='kova', env={}, target=SimpleNamespace(name='windows-arm64'))
        half = windows_cases.case_watch.CPU_US // 2
        rows = {name: dict(timing=dict(cpu_us=cpu)) for name, cpu in [('quiet', half - 1), ('slow', half)]}

        def report(argv, env):
            Path(argv[-1].removeprefix('--report=')).touch()
            return SimpleNamespace(returncode=0)

        with (patch.object(target_cases, 'case_paths'), patch.object(windows_cases, 'stage_cases'),
              patch.object(windows_cases, 'case_rows', return_value=rows), patch('subprocess.run', report),
              TemporaryDirectory() as store, redirect_stdout(io.StringIO()) as output):
            list(windows_cases.passes(compiler, 'answer', Path(store), rows))
        self.assertNotIn('quiet', output.getvalue())
        for mode in windows_cases.MODES:
            self.assertIn(f'windows-arm64: answer: {mode}: slow: {half / 1e6:.2f} CPU seconds', output.getvalue())

    def test_a_case_is_as_its_worst_mode(self):
        rows = [dict(case='a', status=status) for status in ('pass', 'fail', 'decline', 'not-run')]
        self.assertEqual(windows_cases.worse(rows)['status'], 'fail')
        self.assertEqual(windows_cases.worse(rows[:1] + rows[2:])['status'], 'decline')
        self.assertEqual(windows_cases.worse(rows[:1] + rows[3:])['status'], 'pass')
        refused = [dict(rows[2], first_blocker=why) for why in ('listed', 'new')]
        self.assertEqual(windows_cases.worse(refused)['blockers'], ['listed', 'new'])

    def test_a_pass_cannot_cover_a_missing_run_in_another_mode(self):
        name = 'streams'
        for missed in windows_cases.MODES:
            modes = [{name: dict(case=name, status='not-run' if label == missed else 'pass')} for label in windows_cases.MODES]
            with TemporaryDirectory() as tmp, patch.object(windows_cases, 'passes', return_value=modes), redirect_stdout(io.StringIO()) as log:
                path = Path(tmp) / 'batch'
                path.write_text(json.dumps(dict(name='a' * 40, case=name, count=1, notes=[])) + '\n')
                self.assertEqual(windows_cases.judge(SimpleNamespace(target=build_windows.DEFAULT), Path(tmp), path, {name}, False), 1)
                self.assertIn(f'nothing ran in {missed}', log.getvalue())

    def test_a_whole_mode_cannot_disappear(self):
        mode = {'streams': dict(case='streams', status='pass')}
        with TemporaryDirectory() as tmp, patch.object(windows_cases, 'passes', return_value=[mode, mode]):
            path = Path(tmp) / 'batch'
            path.write_text(json.dumps(dict(name='a' * 40, case='streams', count=1, notes=[])) + '\n')
            with self.assertRaisesRegex(SystemExit, 'expected 3 case reports'):
                windows_cases.judge(SimpleNamespace(target=build_windows.DEFAULT), Path(tmp), path, {'streams'}, False)

    def test_a_batch_must_be_whole(self):
        line = json.dumps(dict(name='a' * 40, case='one', count=2, notes=[])) + '\n'
        for text in ('', line, line * 2):
            with TemporaryDirectory() as tmp, self.assertRaises((SystemExit, FileExistsError)):
                path = Path(tmp) / 'batch'
                path.write_text(text)
                windows_cases.answers(path, Path(tmp))

    def test_a_missing_program_needs_a_refusal_of_that_program(self):
        for program in ('first.exe', 'second.exe'):
            with TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()):
                path = Path(tmp) / 'batch'
                path.write_text(''.join(json.dumps(dict(name=key * 40, case='one', count=2, program=file, notes=[note])) + '\n'
                                        for key, file, note in [('a', program, 'not started: Windows error 2'),
                                                                ('b', 'first.exe', 'taken by Defender: one')]))
                if program == 'first.exe':
                    self.assertEqual(windows_cases.answers(path, Path(tmp)), {'one': {'taken by Defender: one'}})
                else:
                    with self.assertRaisesRegex(SystemExit, 'second.exe'):
                        windows_cases.answers(path, Path(tmp))

    def test_only_the_listed_defender_refusal_is_known(self):
        for name, refusal, expected in [('writer_discard', True, 0), ('writer_discard', False, 1), ('streams', True, 1)]:
            notes = [f'taken by Defender: {name}'] if refusal else ['stopped: time limit']
            modes = [{name: dict(case=name, status=status)} for status in ('pass', 'fail', 'pass')]
            with TemporaryDirectory() as tmp, patch.object(windows_cases, 'passes', return_value=modes), redirect_stdout(io.StringIO()):
                path = Path(tmp) / 'batch'
                path.write_text(json.dumps(dict(name='a' * 40, case=name, program='tests.exe', count=1, notes=notes)) + '\n')
                self.assertEqual(windows_cases.judge(SimpleNamespace(target=build_windows.DEFAULT), Path(tmp), path, {name}, False), expected)

    def test_the_exceptions_name_cases_that_exist(self):
        for target in ('windows-x86_64', 'windows-arm64'):
            self.assertFalse(target_cases.read_exceptions(target).names() - target_cases.case_paths().keys())


class Traces(unittest.TestCase):
    def test_only_what_a_development_build_adds_goes(self):
        text = (b'stderr:\n| panic: division by zero at a.kova:1:2\n|   in share a.kova:1:2\n|   ... 3 sites omitted\n|   in main  a.kova:9:1\n'
                b'|   in the end\n|   ... just words\nexit: SIGABRT\n')
        self.assertEqual(case_snapshot.without_traces(text),
                         b'stderr:\n| panic: division by zero at a.kova:1:2\n|   in the end\n|   ... just words\nexit: SIGABRT\n')


if __name__ == '__main__':
    unittest.main()
