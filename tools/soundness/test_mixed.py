"""Checks for the random functions of mixed.py that need no compiler; `fast`'s step mixed-fuzz runs a sample with one."""
import contextlib
import io
import os
import re
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import mixed  # noqa: E402

# A compiler that refuses function 2, gives a wrong value in function 1 and lets everything else pass.
STANDIN = r'''
import os, re, sys, time
from pathlib import Path
lines = Path('src/m.test.kova').read_text().split('\n')
marks = {int(l.split()[-1]): i for i, l in enumerate(lines, 1) if l.startswith('// # function ')}
if os.environ.get('STANDIN') == 'refuses' and marks:
    print(*(f'src/m.test.kova:{at + 1}:1: error[moved]: no' for at in marks.values()), sep='\n')
    raise SystemExit(1)
if os.environ.get('STANDIN') == 'warns' and '--release' in sys.argv and marks:
    print(*(f'src/m.test.kova:{at + 1}:1: warning[unused-local]: no' for at in marks.values()), sep='\n')
    raise SystemExit(1)
if 2 in marks:
    print(f'src/m.test.kova:{marks[2] + 1}:1: error[moved]: no')
    raise SystemExit(1)
if sys.argv[1] == 'test' and 1 in marks:
    print('  FAIL  src/m.test.kova "f1": panic: got 3 want 4')
    raise SystemExit(1)
if sys.argv[1] == 'test':
    if 4 in marks and os.environ.get('STANDIN') == 'hangs':
        time.sleep(60)
    print(*(f'pass  src/m.test.kova "f{n}"' for n in marks if n != 4 or os.environ.get('STANDIN') != 'loses a test'), sep='\n')
'''


def mixed_says(*words):
    out = io.StringIO()
    with contextlib.redirect_stdout(out), unittest.mock.patch.object(sys, 'argv', ['mixed.py', *map(str, words)]):
        status = mixed.main()
    return status, out.getvalue()


class MixedTest(unittest.TestCase):
    def test_a_seed_and_a_number_replay_whatever_the_hash_seed(self):
        code = ('import mixed as m; print([(n, m.AREAS[a].made(5, n)) for a in m.AREAS for n in m.AREAS[a].numbers(5, 0, 12)])')
        first, second = (subprocess.check_output([sys.executable, '-B', '-c', code], cwd=HERE, env={**os.environ, 'PYTHONHASHSEED': h}) for h in '12')
        self.assertEqual(first, second)
        self.assertGreater(len(first), 10_000)

    def test_a_function_that_took_the_generator_several_attempts_can_be_made_smaller(self):
        attempt, whole = mixed.mixed_statements.accepted('sync', 910006, 1602)
        self.assertGreater(attempt, 0)
        less = [f for n in range(1, 20) if (f := mixed.AREAS['sync'].made(910006, 1602, frozenset({n}))) and len(f.lines) < len(whole.lines)]
        self.assertGreater(len(less), 5)

    def test_a_shape_that_is_known_is_in_the_table(self):
        for name, area in mixed.AREAS.items():
            for n in area.numbers(3, 0, 200):
                self.assertLessEqual(set(area.made(3, n).tags), set(mixed.KNOWN), name)

    def test_a_find_says_how_to_replay_it_and_the_rest_still_runs(self):
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp:
            kova = Path(tmp, 'kova')
            kova.write_text(f'#!{sys.executable}\n{STANDIN}')
            kova.chmod(0o755)
            common = ('--kova', kova, '--out', Path(tmp, 'out'), '--seed', 9)
            status, out = mixed_says('run', *common, '--area', 'calls', '--count', 60, '--modes', 'test')
            self.assertEqual(status, 1)
            self.assertRegex(out, r'(?m)^FAIL WRONG test: calls 1: python3 tools/soundness/mixed\.py reduce calls 1 --mode test --kova KOVA --seed 9 -- .*got 3 want 4')
            self.assertIn('1 refused, moved', out)
            self.assertRegex(out, r'(?m)^mixed: seed 9: 59 functions run, 1 finds, 0 known; \d+ CPU-s, \d+ s wall$')
            self.assertIn('fn walk1', Path(tmp, 'out/finds.txt').read_text())
            status, out = mixed_says('reduce', 'calls', 1, *common)
            self.assertEqual(status, 1)
            self.assertIn('fn walk1', out)
            left = Path(tmp, 'out/calls-1/src/m.test.kova').read_text().split(mixed.MARK)[1]
            self.assertLess(len(left), len('\n'.join(mixed.AREAS['calls'].made(9, 1).lines)))  # what can go is gone
            status, out = mixed_says('reduce', 'calls', 3, *common)
            self.assertEqual((status, out), (0, 'calls 3: right\n'))
            status, out = mixed_says('run', *common, '--area', 'calls', '--start', 3, '--count', 57, '--modes', 'test')
            self.assertEqual(status, 0)
            self.assertTrue(re.search(r'57 functions run, 0 finds', out))

    def test_a_hang_a_test_that_did_not_run_and_a_refusal_of_most_are_red(self):
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp:
            kova = Path(tmp, 'kova')
            words = ('run', '--kova', kova, '--out', Path(tmp, 'out'), '--area', 'calls', '--start', 3, '--count', 2, '--modes', 'test,test --release')
            for does, said in (('hangs', 'FAIL WRONG test: calls 4: .* -- no end after 1 s'),
                               ('loses a test', 'FAIL WRONG test: calls 4: .* -- no test ran of 1 functions'),
                               ('refuses', 'FAIL calls: `check` accepts 0 of 2 functions'),
                               ('warns', r'FAIL calls: `test --release` ran 0 of the 2 functions that `check` accepts')):
                with self.subTest(does), unittest.mock.patch.object(mixed, 'TIMEOUT', 1), unittest.mock.patch.dict(os.environ, STANDIN=does):
                    kova.write_text(f'#!{sys.executable}\n{STANDIN}')
                    kova.chmod(0o755)
                    status, out = mixed_says(*words)
                    self.assertEqual(status, 1)
                    self.assertRegex(out, said)
            with self.assertRaises(FileNotFoundError):
                mixed_says('run', '--kova', Path(tmp, 'none'), '--out', Path(tmp, 'out'), '--area', 'calls', '--count', 3)


if __name__ == '__main__':
    unittest.main()
