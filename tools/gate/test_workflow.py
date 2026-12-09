"""The workflow's side of a hosted run: whether a commit is judged, and the job summary."""

import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
import urllib.error

import workflow
from workflow import judged_by, keep, red_lanes, summary


def job(conclusion, name='x86-64 Linux'):
    return {'name': name, 'steps': [{'name': 'Checkout', 'conclusion': 'success'}, {'name': 'Run', 'conclusion': conclusion}]}


class Judged(unittest.TestCase):
    def test_only_the_same_job_of_another_whole_main_whose_run_step_ended_judges_the_commit(self):
        runs = [{'id': 1, 'display_title': 'main', 'html_url': 'one'},
                {'id': 2, 'display_title': 'main --only cases', 'html_url': 'two'},
                {'id': 3, 'display_title': 'main', 'html_url': 'three'},
                {'id': 4, 'display_title': 'main', 'html_url': 'four'}]
        jobs = {1: [job('cancelled'), job('success', 'arm64 macOS')], 2: [job('success')], 3: [job('skipped')],
                4: [job('failure'), job('cancelled', 'arm64 macOS')]}
        self.assertEqual(judged_by(runs, jobs.get, 9, 'x86-64 Linux'), 'four')
        self.assertIsNone(judged_by(runs, jobs.get, 4, 'x86-64 Linux'))
        self.assertIsNone(judged_by(runs[:3], jobs.get, 9, 'x86-64 Linux'))
        self.assertEqual(judged_by(runs, jobs.get, 9, 'arm64 macOS'), 'one')
        self.assertIsNone(judged_by(runs[1:], jobs.get, 9, 'arm64 macOS'))

    def test_an_api_error_runs_the_commit_rather_than_skip_it_or_fail(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            out = Path(tmp) / 'output'
            env = {'GITHUB_REPOSITORY': 'o/r', 'GITHUB_SHA': 'c' * 40, 'WORKFLOW': 'tests.yml', 'JOB': 'x86-64 Linux',
                   'GITHUB_RUN_ID': '9', 'GITHUB_OUTPUT': str(out)}
            with (patch.dict('os.environ', env), patch('builtins.print'),
                  patch.object(workflow, 'api', side_effect=urllib.error.URLError('down'))):
                self.assertEqual(workflow.judged(), 0)
            self.assertEqual(out.read_text(), 'skip=false\n')

    def test_only_runs_of_main_are_asked(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            env = {'GITHUB_REPOSITORY': 'o/r', 'GITHUB_SHA': 'c' * 40, 'WORKFLOW': 'tests.yml', 'JOB': 'x86-64 Linux',
                   'GITHUB_RUN_ID': '9', 'GITHUB_OUTPUT': str(Path(tmp) / 'output')}
            with (patch.dict('os.environ', env), patch('builtins.print'),
                  patch.object(workflow, 'api', return_value={'workflow_runs': []}) as api):
                workflow.judged()
            self.assertIn('branch=main&', api.call_args.args[0])


class AsMain(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp'))
        self.root = Path(tmp)
        self.git('init', '--quiet', '--initial-branch=main')
        self.git('commit', '--quiet', '--allow-empty', '-m', 'one')
        self.first = self.git('rev-parse', 'HEAD')
        self.git('switch', '--quiet', '-c', 'fix')
        self.git('commit', '--quiet', '--allow-empty', '-m', 'two')

    def git(self, *argv):
        return subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@t', *argv], cwd=self.root,
                              check=True, capture_output=True, text=True).stdout.strip()

    def as_main(self, env):
        with patch.dict('os.environ', env, clear=True):
            workflow.as_main(self.root)

    def test_a_job_on_another_branch_checks_its_commit_as_main(self):
        self.as_main({'GITHUB_ACTIONS': 'true', 'GITHUB_REF': 'refs/heads/main'})
        self.assertEqual(self.git('rev-parse', 'main'), self.first)
        self.git('branch', '--delete', '--force', 'main')  # as a job's checkout of `fix` has no main
        self.as_main({'GITHUB_ACTIONS': 'true', 'GITHUB_REF': 'refs/heads/fix'})
        self.assertEqual(self.git('rev-parse', 'main'), self.git('rev-parse', 'HEAD'))

    def test_never_moves_a_main_nor_runs_outside_a_job(self):
        detached = ['switch', '--quiet', '--detach', 'main']
        for env, checkout in [({'GITHUB_ACTIONS': 'true', 'GITHUB_REF': 'refs/heads/fix'}, []),
                              ({'GITHUB_ACTIONS': 'true', 'GITHUB_REF': 'refs/tags/v1'}, detached),
                              ({'GITHUB_REF': 'refs/heads/fix'}, []),
                              ({'GITHUB_ACTIONS': 'true', 'GITHUB_REF': ''}, []),
                              ({'GITHUB_REF': 'refs/heads/main'}, []),
                              ({}, [])]:
            with self.subTest(env=env, checkout=checkout):
                if checkout:
                    self.git(*checkout)
                    self.git('commit', '--quiet', '--allow-empty', '-m', 'three')
                with self.assertRaises(SystemExit):
                    self.as_main(env)
                self.assertEqual(self.git('rev-parse', 'main'), self.first)


class Setup(unittest.TestCase):
    def test_a_run_of_a_lane_no_job_runs_fails_every_job_before_it_installs_anything(self):
        with (patch.dict('os.environ', {'ONLY': 'linux-arm64-16k'}), patch('subprocess.run') as run,
              self.assertRaisesRegex(SystemExit, 'no job of this workflow runs linux-arm64-16k')):
            workflow.setup('/missing')
        run.assert_not_called()


class Summary(unittest.TestCase):
    def test_the_lane_table_and_the_sections_of_the_lanes_that_did_not_pass(self):
        report = ('# Native test report\n\n| Lane | Verdict |\n| cases | FAIL |\n\n## Verdict lines\n\n'
                  '### bench: skip\n- not triggered\n\n### cases: FAIL\n- exit 1\n\n### core: incomplete\n- stopped\n\n'
                  '### difftest: pass\n- exit 0\n')
        red = red_lanes({'lanes': {'bench': ['skip', None], 'cases': ['FAIL', 3.0], 'core': ['incomplete', 1.0],
                                   'difftest': ['pass', 2.0]}})
        self.assertEqual(red, ['cases', 'core'])
        self.assertEqual(summary(report, red), '# Native test report\n\n| Lane | Verdict |\n| cases | FAIL |\n'
                                               '\n### cases: FAIL\n- exit 1\n\n### core: incomplete\n- stopped\n')

    def test_the_artifact_keeps_the_report_and_the_logs_of_the_lanes_that_did_not_pass(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            folder, out = Path(tmp) / 'sha', Path(tmp) / 'out'
            for lane in ('cases', 'difftest'):
                (folder / 'runs/run-1' / lane).mkdir(parents=True)
                (folder / 'runs/run-1' / lane / 'run.log').write_text(lane)
            (folder / 'verdicts.json').write_text(json.dumps(
                {'receipts': 'runs/run-1', 'lanes': {'cases': ['FAIL', 1.0], 'difftest': ['pass', 1.0]}}))
            for name in ('REPORT.md', 'plan.json', 'result'):
                (folder / name).write_text(name)
            self.assertEqual(keep(folder, out), ['cases'])
            self.assertEqual(sorted(str(p.relative_to(out)) for p in out.rglob('*') if p.is_file()),
                             ['REPORT.md', 'plan.json', 'result', 'runs/run-1/cases/run.log', 'verdicts.json'])


if __name__ == '__main__':
    unittest.main()
