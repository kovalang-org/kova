"""Tests for receipt validation and interrupted-run retries."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
import io
from types import SimpleNamespace
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from batch import Gate, execute, read_plan
from chunks import CaseLanes, Lane
from test_test_cli import FastCheckout


class Resume(unittest.TestCase):
    def test_green_retry_dispatches_the_rest_including_previous_passes(self):
        lane = Lane('cases', {'a-pass', 'z-red'}, 24)
        order = []

        def dispatch(gate, lane, label, targets, jobs):
            red = {'z-red'} if not order else set()
            order.append(targets)
            return {n: {'case': n} for n in targets}, red, ['red'] if red else []

        with (TemporaryDirectory(prefix='kova-gate-unit.', dir='/var/tmp') as tmp,
              ThreadPoolExecutor(1) as pool, patch('chunks.run_chunk', side_effect=dispatch),
              redirect_stdout(io.StringIO())):
            first = Gate(Path(tmp), {}, 'commit')
            CaseLanes(first, [lane], 3).run(pool)
            retry = Gate(Path(tmp), first.config, 'fix')
            cases = CaseLanes(retry, [lane], 3)
            cases.retry()
            order.append('normal check')
            rows = cases.run(pool)
            self.assertEqual(order, [['a-pass', 'z-red'], ['z-red'], 'normal check', ['a-pass']])
            self.assertEqual(set(rows[lane.name]), lane.names)
            self.assertFalse(retry.failed(lane.name))
            self.assertEqual(list((Path(tmp) / lane.name / 'failed-cases').iterdir()), [])

    def test_interrupted_run_artifacts_do_not_appear_in_resume_report(self):
        cfg = {'base': 'base', 'slowest': 10}
        with TemporaryDirectory(prefix='kova-gate-unit.', dir='/var/tmp') as tmp:
            root = Path(tmp)
            first = Gate(root, cfg, 'commit')
            lane = first.artifacts / 'previous-lane'
            lane.mkdir()
            first.write_jsonl(lane / 'cases.jsonl', [
                {'case': 'old-case', 'status': 'pass', 'timing': {'wall_us': 1}},
            ])
            retry = Gate(root, cfg, 'fix')
            retry.report('interrupted')
            report = (root / 'REPORT.md').read_text()
            self.assertNotIn('old-case', report)
            self.assertNotIn(str(first.artifacts.relative_to(root)), report)
            self.assertIn(str(retry.artifacts.relative_to(root)), report)
            self.assertEqual((first.artifacts / 'candidate').read_text(), 'commit\n')
            self.assertEqual((retry.artifacts / 'candidate').read_text(), 'fix\n')

    def test_unexpected_exception_cannot_leave_a_green_report(self):
        def crash(gate):
            gate.finish('prerequisite')
            raise RuntimeError('unexpected error before last check starts')

        with TemporaryDirectory(prefix='kova-gate-unit.', dir='/var/tmp') as tmp:
            with (patch.object(Gate, 'preflight'), patch('batch.batch', side_effect=crash),
                  redirect_stdout(io.StringIO()), self.assertRaisesRegex(RuntimeError, 'unexpected error')):
                execute(Path(tmp), {'base': 'base', 'slowest': 10},
                        SimpleNamespace(base='base', paths=()), 'commit')
            self.assertIn('Result: **incomplete**.', (Path(tmp) / 'REPORT.md').read_text())

    def test_resume_needs_matching_plan_version_and_commit(self):
        with TemporaryDirectory(prefix='kova-gate-unit.', dir='/var/tmp') as tmp:
            plan = Path(tmp) / 'plan.json'
            for contents in ('{"version": 2, "options": {}}', '{"version": 4, "candidate": "old"}'):
                plan.write_text(contents)
                with self.assertRaisesRegex(ValueError, 'cannot resume this plan'):
                    read_plan(Path(tmp), 'current')


class FastSnapshot(FastCheckout):
    def command(self, *args, **kwargs):
        self.write('guide.md', 'changed again\n')
        return super().command(*args, **kwargs)

    def test_input_changed_after_planning_cannot_pass_or_be_reused(self):
        self.write('guide.md', 'edit\n')
        with self.assertRaisesRegex(ValueError, 'source changed during fast'):
            self.fast()
        self.assertFalse((self.root / '.git/kova-test/fast').exists())
        self.assertIn('markdown', self.commands)
