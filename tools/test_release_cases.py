"""release/cases.py: how the ordinary pass with an archive's `kova` is judged on x86-64 Linux."""

import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / 'release/cases.py'
spec = importlib.util.spec_from_file_location('release_cases', SCRIPT)
cases = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cases)

SKIP = 'skip b: the build is for `linux-x86_64`, not `macos-arm64`, which its `needs.txt` names; expected.txt kept'


class JudgeOrdinary(unittest.TestCase):
    def judge(self, rows, status=0, lines=(), names=('a', 'b'), text=None):
        with tempfile.TemporaryDirectory() as scratch:
            report = Path(scratch) / 'report.jsonl'
            if rows is not None:
                report.write_text(text if text is not None else
                                  ''.join(json.dumps({'case': name, 'class': 'eligible', 'status': status_})
                                          + '\n' for name, status_ in rows.items()))
            return cases.judge_ordinary(status, list(lines), report, set(names))

    def test_every_case_passes_or_is_skipped_by_its_needs(self):
        self.assertEqual(self.judge({'a': 'pass', 'b': 'not-run'}, lines=[SKIP]), [])

    def test_a_failing_case_fails(self):
        problems = self.judge({'a': 'pass', 'b': 'fail'}, status=1)
        self.assertIn('the case runner exited 1', problems)
        self.assertTrue(any(p.startswith('b: ') for p in problems), problems)

    def test_a_case_not_run_for_another_reason_fails(self):
        self.assertTrue(self.judge({'a': 'pass', 'b': 'not-run'}))

    def test_a_case_the_report_lacks_fails(self):
        self.assertEqual(self.judge({'a': 'pass'}), ['b: no row in the report'])

    def test_a_runner_that_stops_fails(self):
        self.assertTrue(self.judge({'a': 'pass'}, status=-6, text='{"case": "a", "sta'))
        self.assertEqual(len(self.judge(None, status=-6)), 2)  # its exit and no report

    def test_a_runner_that_writes_nothing_fails(self):
        self.assertEqual(len(self.judge({}, text='')), 2)


if __name__ == '__main__':
    unittest.main()
