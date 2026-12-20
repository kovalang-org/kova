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

    def test_decline_leaves_missing_scratch_input_unrun_but_attempts_next_build(self):
        self.fixture(('producer', 'exit: 0\n'), ('consumer < $TMPDIR/missing', 'exit: 0\n'), ('another', 'exit: 0\n'))
        with patch('case_program.command', side_effect=[(125, b'', b'native build blocked: first\n'),
                                                       (125, b'', b'native build blocked: second\n')]):
            row, actions, message = written.run('unused', self.case, self.work, self.root)
        self.assertEqual(message, '')
        self.assertEqual(row['status'], 'decline')
        self.assertEqual(row['first_blocker'], 'first')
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

    def test_unmarked_125_is_a_failed_build(self):
        self.fixture(('main', 'exit: 125\n'))
        with patch('case_program.command', return_value=(125, b'', b'native build blocked: \n')):
            row, _, message = written.run('unused', self.case, self.work, self.root)
        self.assertIn('build failed', message)
        self.assertEqual(row['status'], 'fail')
