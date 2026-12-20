"""Release archive case reports and verdicts."""

import importlib.util
import io
import json
import sys
import tarfile
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).resolve().parent / 'release/cases.py'
spec = importlib.util.spec_from_file_location('release_cases', SCRIPT)
cases = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cases)

SKIP = 'skip beta: the build is for `linux-x86_64`, not `macos-arm64`, which its `needs.txt` names; expected.txt kept'
COST = dict(cpu_us=1, wall_us=2)


def row(name):
    actions = [dict(kind=kind, cost=COST) for kind in ('test_default', 'format')]
    return {'case': name, 'class': 'eligible', 'status': 'pass', 'timing': dict(COST, actions=actions)}


class Archive(unittest.TestCase):
    platform = 'linux-x86_64'
    flags = ['--mode=ordinary']
    library = 'libkova-runtime-dev.so'

    def setUp(self):
        import case_files

        self.enterContext(patch.object(case_files, 'HOST', self.platform))
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.top = root / f'kova-{self.platform}'
        self.runtime = self.top / 'kova-runtime' / self.library
        self.runtime.parent.mkdir(parents=True)
        self.runtime.write_bytes(b'runtime')
        self.kova = self.top / 'kova'
        self.kova.write_bytes(b'compiler')
        self.kova.chmod(0o755)
        self.archive = root / 'archive.tar.gz'
        for name in ('alpha', 'beta', 'ignored'):
            case = root / 'tests/cases/programs' / name
            case.mkdir(parents=True)
            (case / 'expected.txt').write_text('exit: 0\n')
        self.beta = root / 'tests/cases/programs/beta'
        self.rows = [row('alpha'), row('beta')]
        self.lines = ['cases: 2 cases, 0 failed']
        self.enterContext(patch.object(cases, 'ROOT', root))
        self.enterContext(patch.object(cases.target_cases, 'host_target', return_value=self.platform))
        self.enterContext(patch.dict('os.environ', PATH='', KOVA='/wrong', KOVA_INTERNAL_RUNNER='bad', KOVA_SELFHOST_RUNTIME_BIN='/wrong'))
        self.enterContext(patch.object(sys, 'argv', [str(SCRIPT), str(self.archive), '--filter=pha,bet', '--jobs=2']))
        self.log = self.enterContext(patch('sys.stdout', new_callable=io.StringIO))

    def judge(self, *, status=0, truncate=False, replace=None, absent=False):
        with tarfile.open(self.archive, 'w:gz') as tar:
            tar.add(self.top, arcname=self.top.name)

        def runner(argv, *, env):
            prefix = [*cases.target_cases.DELEGATED, sys.executable, cases.chunks.PYTHON_RUNNER]
            self.assertEqual(argv[:len(prefix)], prefix)
            kova, staged, *flags, jobs, report = argv[len(prefix):]
            self.assertEqual((flags, jobs), (self.flags, '--jobs=2'))
            self.assertNotIn('KOVA_INTERNAL_RUNNER', env)
            self.assertEqual({p.name for p in staged.iterdir()}, {'alpha', 'beta'})
            self.assertNotIn('KOVA', env)
            self.assertNotIn('KOVA_SELFHOST_RUNTIME_BIN', env)
            self.assertEqual(kova, staged.parent / self.top.name / 'kova')
            self.assertEqual(kova.read_bytes(), b'compiler')
            self.assertEqual((kova.parent / self.runtime.relative_to(self.top)).read_bytes(), b'runtime')
            if replace:
                (kova.parent / replace.relative_to(self.top)).write_bytes(b'other')
            # The runner's own copies must not authorize a missing action.
            (staged / 'beta/expected.txt').unlink()
            self.report = Path(report.removeprefix('--report='))
            self.data = b''.join(json.dumps(item).encode() + b'\n' for item in self.rows)
            if truncate:
                self.data = self.data[:-1]
            if not absent:
                self.report.write_bytes(self.data)
            return status, self.lines

        with patch.object(cases, 'run', runner):
            return cases.main()


class Ordinary(Archive):
    def test_keep_original_report_even_on_failure(self):
        self.assertEqual(self.judge(), 0)
        self.assertFalse(self.report.exists())
        self.assertIn('runner=python archive sha256=', self.log.getvalue())
        output = self.archive.with_name('case report.jsonl')
        sys.argv.extend(['--report', str(output)])
        for status, cut in ((0, False), (1, False), (125, False), (-9, True), (0, True)):
            with self.subTest(status=status, cut=cut):
                expected = int(cut or status != 0)
                self.assertEqual(self.judge(status=status, truncate=cut), expected, self.log.getvalue())
                self.assertEqual(self.report, output)
                self.assertEqual(output.read_bytes(), self.data)
                output.unlink()
        self.assertEqual(self.judge(absent=True), 1)
        self.assertFalse(output.exists())

    def test_stale_report_is_never_used(self):
        output = self.archive.with_name('old.jsonl')
        sys.argv.extend(['--report', str(output)])
        output.write_bytes(b'old')
        with patch('sys.stderr', new_callable=io.StringIO), patch.object(cases, 'run') as run:
            with self.assertRaises(SystemExit) as error:
                cases.main()
            self.assertEqual(error.exception.code, 2)
            run.assert_not_called()
        self.assertEqual(output.read_bytes(), b'old')

    def test_only_the_archive_compiler_and_its_runtime(self):
        self.assertEqual(self.judge(), 0, self.log.getvalue())
        for path in (self.archive, self.kova):
            self.assertIn(cases.verdicts.compiler_digest(path), self.log.getvalue())
        for path in (self.kova, self.runtime):
            self.assertEqual(self.judge(replace=path), 1)
        self.runtime.unlink()
        self.assertEqual(self.judge(), 1)

    def test_no_link_to_a_different_compiler(self):
        self.kova.unlink()
        self.kova.symlink_to(sys.executable)
        self.assertEqual(self.judge(), 1)

    def test_complete_report_and_success_required(self):
        self.assertEqual(self.judge(status=1), 1)
        self.assertEqual(self.judge(truncate=True), 1)
        self.rows[1]['status'] = 'fail'
        self.assertEqual(self.judge(), 1)
        self.rows[1]['status'] = 'pass'
        self.rows.append(row('extra'))
        self.assertEqual(self.judge(), 1)
        self.rows.pop()
        self.rows[1]['timing']['actions'].pop()
        self.assertEqual(self.judge(), 1)
        self.rows.pop()
        self.assertEqual(self.judge(), 1)

    def test_only_skips_authorized_by_the_target(self):
        self.rows[1]['status'] = 'not-run'
        self.rows[1]['timing']['actions'] = []
        self.lines.extend([SKIP, 'cases: 1 case(s) skipped for missing prerequisites, named above'])
        self.assertEqual(self.judge(), 1)
        (self.beta / 'needs.txt').write_text('targets: macos-arm64\n')
        self.assertEqual(self.judge(), 0, self.log.getvalue())
        self.lines[1] = 'skip beta: missing cc'
        self.assertEqual(self.judge(), 1)


class Mac(Archive):
    platform = 'macos-arm64'
    library = 'libkova-runtime-dev-threads.dylib'

    def setUp(self):
        super().setUp()
        self.enterContext(patch.object(cases.target_cases, 'DELEGATED', []))
        self.enterContext(patch.object(cases.target_cases, 'corpus', return_value={'alpha', 'beta', 'ignored'}))
        self.ratchet = cases.target_cases.Ratchet({'alpha', 'ignored'})
        self.enterContext(patch.object(cases.target_cases, 'read_ratchet', return_value=self.ratchet))

    def test_ordinary_report_and_native_ratchet(self):
        output = self.archive.with_name('native.jsonl')
        sys.argv.extend(['--report', str(output)])
        for status in (0, 1, 125, -9):
            self.assertEqual(self.judge(status=status), int(status == -9), self.log.getvalue())
            self.assertEqual(output.read_bytes(), self.data)
            output.unlink()
        self.assertIn('runner=python archive sha256=', self.log.getvalue())
        self.assertNotIn('beta', self.ratchet.passing)
        self.rows[1].update(status='decline', first_blocker='not supported')
        self.assertEqual(self.judge(status=125), 0, self.log.getvalue())
        output.unlink()
        self.ratchet.passing.add('beta')
        self.assertEqual(self.judge(status=125), 1)
        self.assertEqual(output.read_bytes(), self.data)

    def test_only_known_failures_are_allowed(self):
        self.rows[1]['status'] = 'fail'
        self.lines = ['cases: 2 cases, 1 failed']
        self.assertEqual(self.judge(status=1), 1)
        self.ratchet.failing['beta'] = 'known failure'
        self.assertEqual(self.judge(status=1), 0, self.log.getvalue())

    def test_exact_actions_and_identity_before_ratchet(self):
        with patch.object(cases.target_cases, 'check') as check:
            self.assertEqual(self.judge(replace=self.runtime), 1)
            self.assertEqual(self.judge(truncate=True), 1)
            self.assertEqual(self.judge(absent=True), 1)
            self.rows[1]['timing']['actions'].reverse()
            self.assertEqual(self.judge(), 1)
            self.rows[1]['status'] = 'fail'
            self.lines = ['cases: 2 cases, 1 failed']
            self.rows[1]['timing']['actions'].pop()
            self.assertEqual(self.judge(status=1), 1)
            self.rows.pop()
            self.assertEqual(self.judge(), 1)
            check.assert_not_called()


class Native(Archive):
    platform = 'linux-arm64'
    flags = ['--mode=written-static', '--target=linux-arm64']

    def setUp(self):
        super().setUp()
        import written_cases

        self.enterContext(patch.object(cases.target_cases, 'corpus', return_value={'alpha', 'beta', 'ignored'}))
        self.ratchet = cases.target_cases.Ratchet({'ignored'}, qemu={'alpha': 'requires native execution'})
        self.enterContext(patch.object(cases.target_cases, 'read_ratchet', return_value=self.ratchet))
        for item in self.rows:
            case = self.beta.with_name(item['case'])
            (case / 'runs.txt').write_text('--sanitize main\n')
            (case / 'expected.txt').write_text('exit: 0\n\nrun: --sanitize main\nexit: 0\n')
            item['class'] = 'sanitizer-only'
            item['timing']['actions'] = [dict(kind='run', variant='--sanitize main', cost=COST)]
            item['written_static'] = written_cases.detail('passed')
            item['written_static']['actions']['passed'] = 1
        self.lines = ['linux-arm64 cases: 2 cases, 0 failed',
                      *written_cases.summary([item['written_static'] for item in self.rows], self.platform)]

    def test_keep_native_report_on_worker_failure(self):
        output = self.archive.with_name('native.jsonl')
        sys.argv.extend(['--report', str(output)])
        self.rows[0].pop('timing')
        self.rows[0]['status'] = 'fail'
        with patch.object(cases.target_cases, 'check') as check:
            self.assertEqual(self.judge(status=1), 1)
            check.assert_not_called()
        self.assertEqual(output.read_bytes(), self.data)
        self.assertIn('linux-arm64 revision=', self.log.getvalue())
        self.assertIn('runner=python', self.log.getvalue())

    def test_native_ratchet_notes_new_pass_but_holds_qemu_exceptions(self):
        for status in (0, 1, 125):
            self.assertEqual(self.judge(status=status), 0, self.log.getvalue())
        self.assertNotIn('beta', self.ratchet.passing)
        self.assertEqual(self.judge(status=-9), 1)
        item = self.rows[0]
        item['status'] = 'decline'
        lane = item['written_static']
        lane['status'] = 'declined'
        lane['actions'].update(passed=0, declined=1)
        item['first_blocker'] = lane['first_blocker'] = 'not supported'
        self.lines[1:] = [line.replace('2 passed, 0 not yet', '1 passed, 1 not yet') for line in self.lines[1:]]
        self.assertEqual(self.judge(status=125), 1)
        self.ratchet.qemu.clear()
        self.assertEqual(self.judge(status=125), 0, self.log.getvalue())

    def test_reject_before_ratchet(self):
        with patch.object(cases.target_cases, 'check') as check:
            self.assertEqual(self.judge(replace=self.runtime), 1)
            self.assertEqual(self.judge(truncate=True), 1)
            self.rows[1]['timing']['actions'].clear()
            self.assertEqual(self.judge(), 1)
            self.rows.pop()
            self.assertEqual(self.judge(), 1)
            check.assert_not_called()
        with patch.object(cases.target_cases, 'host_target', return_value='linux-x86_64'):
            self.assertEqual(self.judge(), 1)


if __name__ == '__main__':
    unittest.main()
