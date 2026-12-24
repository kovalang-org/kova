"""ordinary.py finds a difference between a check and a check with facts, and says so when it compared nothing."""

import argparse
import contextlib
import io
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import ordinary  # noqa: E402
import state_fuzz as sf  # noqa: E402
import state_gen as sg  # noqa: E402

# A compiler that accepts all. With facts it gives up on each statement that has GIVES_UP, or makes no facts; it runs every test.
STUB = '''#!{python}
import json, os, re, sys
from pathlib import Path
GIVES_UP, FACTS, REFUSES = {gives_up!r}, {facts}, {refuses}
files = sorted(Path('src').glob('m*.test.kova'))
if sys.argv[1] == 'test':
    n = sum(f.read_text().count('\\ntest "') for f in files)
    print(f'{{n}} tests: {{n}} passed, 0 failed')
    sys.exit()
census, bad, bodies = os.environ.get('KOVA_INTERNAL_FACTS_CENSUS'), 0, 100
for f in files:
    lines = f.read_text().split('\\n')
    bodies += sum(bool(re.match(r'(pub |test ").*\\bwalk\\d', l)) for l in lines)
    for at, line in enumerate(lines, 1):
        if REFUSES and line.startswith('test "') or census and GIVES_UP and re.search(GIVES_UP, line):
            bad += 1
            print(f'src/{{f.name}}:{{at}}:1: error[{{"type-mismatch" if REFUSES else "cannot-check"}}]: no\\n')
if census and FACTS:
    (Path(census) / 'r.json').write_text(json.dumps(dict(counts=dict(checked=dict(validated=bodies)))))
sys.exit(bad > 0)
'''


class OrdinaryTest(unittest.TestCase):
    def run_with(self, gives_up=None, facts=True, refuses=False, count=60):
        out = Path(self.enterContext(tempfile.TemporaryDirectory()))
        kova = out / 'kova'
        kova.write_text(STUB.format(python=sys.executable, gives_up=gives_up, facts=facts, refuses=refuses))
        kova.chmod(0o755)
        said = io.StringIO()
        with contextlib.redirect_stdout(said):
            failed = ordinary.ordinary(argparse.Namespace(kova=str(kova), against=None, out=out / 'out', count=count, seed=0, jobs=2))
        return failed, said.getvalue()

    def test_a_program_that_only_the_facts_refuse_is_reported_reduced(self):
        for shape in (r'^ *ptr::write\(.*mk_', r'= tried(_s)?\('):  # also: the generator writes both
            with self.subTest(shape):
                failed, said = self.run_with(shape)
                self.assertTrue(failed)
                program = said.split('the smallest reduced\n')[1].split('#####')[0]
                self.assertRegex(program, '(?m)' + shape)
                self.assertLess(program.count('\n'), 12)

    def test_no_difference_passes_and_counts(self):
        failed, said = self.run_with()
        self.assertFalse(failed, said)
        self.assertRegex(said, r'^ordinary: compared [1-9]\d+ valid programs, [1-9]\d* of their tests run: with facts `check` gives up on 0 ')

    def test_a_check_that_makes_no_facts_stops_the_run(self):
        with self.assertRaisesRegex(SystemExit, 'compared nothing'):
            self.run_with(facts=False)

    def test_no_valid_program_or_too_few_fail(self):
        failed, said = self.run_with(refuses=True)
        self.assertTrue(failed)
        self.assertIn('FAILED: compared 0 programs of 60 asked for', said)
        failed, said = self.run_with(count=0)
        self.assertTrue(failed)

    def test_an_anonymous_function_stands_beside_a_view_or_error(self):
        r = sf.Random(5)
        texts = [sf.text_of(sg.Gen(r, only=('failing-view',)).function(), 'walk') for _ in range(40)]
        self.assertTrue(any('[]String!Miss = tried(' in t and ' fn(' in t for t in texts))

    def test_only_this_tool_writes_through_pointers(self):
        r = sf.Random(5)
        some = lambda: ''.join(sf.text_of(sg.Gen(r).function(), 'walk') for _ in range(300))
        self.assertNotIn('ptr::', some())
        with ordinary.Pointers():
            self.assertIn('ptr::write(', some())


if __name__ == '__main__':
    unittest.main()
