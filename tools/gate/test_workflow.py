"""The workflow's side of a hosted run: a branch checked as main, and the job summary."""

import json
from pathlib import Path
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import workflow
from workflow import keep, red_lanes, summary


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
