"""The ordinary pass with an archive's `kova` on x86-64 Linux."""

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


class Ordinary(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.top = root / 'kova-linux-x86_64'
        self.runtime = self.top / 'kova-runtime/libkova-runtime-dev.so'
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
        self.enterContext(patch.object(cases.target_cases, 'host_target', return_value='linux-x86_64'))
        self.enterContext(patch.dict('os.environ', PATH='', KOVA='/wrong', KOVA_SELFHOST_RUNTIME_BIN='/wrong'))
        self.enterContext(patch.object(sys, 'argv', [str(SCRIPT), str(self.archive), '--filter=pha,bet', '--jobs=2']))
        self.log = self.enterContext(patch('sys.stdout', new_callable=io.StringIO))

    def judge(self, *, status=0, truncate=False, replace=None):
        with tarfile.open(self.archive, 'w:gz') as tar:
            tar.add(self.top, arcname=self.top.name)

        def runner(argv, *, env):
            *prefix, kova, staged, mode, jobs, report = argv
            self.assertEqual(prefix, [*cases.target_cases.DELEGATED, sys.executable, cases.chunks.PYTHON_RUNNER])
            self.assertEqual((mode, jobs), ('--mode=ordinary', '--jobs=2'))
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
            text = ''.join(json.dumps(item) + '\n' for item in self.rows)
            Path(report.removeprefix('--report=')).write_text(text[:-1] if truncate else text)
            return status, self.lines

        with patch.object(cases, 'run', runner):
            return cases.main()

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


if __name__ == '__main__':
    unittest.main()
