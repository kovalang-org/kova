"""Checks for source_fuzz.py that need no compiler: a stand-in kova with a planted fault must fail the run."""

import contextlib
import io
from pathlib import Path
import shlex
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))

import source_fuzz as sf  # noqa: E402


class SourceFuzzTest(unittest.TestCase):
    def run_with(self, script, *, count=3, timeout=20):
        with tempfile.TemporaryDirectory() as tmp:
            kova = Path(tmp) / 'kova'
            kova.write_text('#!/bin/sh\n' + script)
            kova.chmod(0o755)
            said = io.StringIO()
            with contextlib.redirect_stdout(said):
                ok = sf.run(kova, 7, count, 2, Path(tmp) / 'out', timeout)
            return ok, said.getvalue(), {p.name: p.read_bytes() for p in Path(tmp).glob('out/*')}

    def test_accepted_and_rejected_files_pass(self):
        for script in ('exit 0', 'echo "p.test.kova:1:1: error[syntax]: no" >&2; exit 1'):
            with self.subTest(script):
                self.assertEqual(self.run_with(script), (True, 'source-fuzz: seeds 7..9: 3 passed, 0 failed\n', {}))

    def test_each_planted_fault_fails_with_its_seed_file_and_replay_command(self):
        for script, why, timeout in (
            ('kill -ABRT $$', 'signal 6', 20),
            ('exit 2', 'exit 2', 20),
            ('echo "panic: index 3 is out of range" >&2; exit 1', 'panic', 20),
            ('echo "error: this is a bug in kova: please report it"; exit 1', 'bug message', 20),
            ('echo "panic: bad token"; exit 0', 'panic', 20),
            ('sleep 60', 'timeout', .2),
        ):
            with self.subTest(why):
                ok, said, saved = self.run_with(script, count=1, timeout=timeout)
                self.assertFalse(ok)
                self.assertIn(f'FAIL source-fuzz: seed 7: {why}: ', said)
                self.assertIn('replay: python3 tools/soundness/source_fuzz.py --start 7 --count 1 ', said)
                self.assertIn('source-fuzz: seeds 7..7: 0 passed, 1 failed\n', said)
                self.assertEqual(saved, {'seed-7.test.kova': sf.damage(sf.sources(), 7)})

    def test_replay_checks_the_same_bytes_with_the_same_compiler(self):
        with tempfile.TemporaryDirectory() as tmp:
            kova = Path(tmp) / 'my kova'
            kova.write_text('#!/bin/sh\ncat "$2" > "$0.input"; exit 2\n')
            kova.chmod(0o755)
            out = Path(tmp) / 'my failures'
            said = io.StringIO()
            # The replay process won't have the corpus that produced the failure.
            cases = Path(tmp) / 'cases'
            cases.mkdir()
            (cases / 'input.kova').write_bytes(b'only_in_this_corpus ' * 50)
            with patch.object(sf, 'CASES', cases), contextlib.redirect_stdout(said):
                self.assertFalse(sf.run(kova, 713, 1, 1, out))
            checked = Path(f'{kova}.input')
            original = checked.read_bytes()
            checked.unlink()
            replay = said.getvalue().split('replay: ')[1].splitlines()[0]
            result = subprocess.run([*shlex.split(replay), '--out', out], cwd=sf.CASES.parents[1], capture_output=True)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(checked.read_bytes(), original)

    def test_a_compiler_that_always_fails_ends_the_run_early(self):
        ok, said, _ = self.run_with('exit 2', count=1000)
        self.assertFalse(ok)
        self.assertLess(said.count('FAIL source-fuzz:'), sf.MAX_FAILURES + 2)

    def test_seeds_replay_and_damage_nearly_every_file(self):
        files = sf.sources()
        whole = {p.read_bytes() for p in files}
        damaged = [sf.damage(files, seed) for seed in range(200)]
        self.assertEqual(damaged, [sf.damage(files, seed) for seed in range(200)])
        self.assertGreater(len(set(damaged) - whole), 180)


if __name__ == '__main__':
    unittest.main()
