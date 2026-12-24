"""Do state_fuzz.py and known_answers.py report a wrong accept, and never read `cannot-check` as one? Asked with planted compilers."""

import argparse
import contextlib
import io
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parent))

import known_answers as ka  # noqa: E402
import state_fuzz as sf  # noqa: E402
import state_gen as sg  # noqa: E402

# `check` of a compiler that finds an error in each line with one of these texts, and a function of the module that is there twice. Like
# `kova`, it leaves `cannot-check` unsaid beside any other error. `unused-local` is a warning.
PLANTED = '''#!%s
import collections, pathlib, re, sys
codes = %r
said, seen, level = [], collections.Counter(), ('error', 'warning')
for path in sorted(pathlib.Path('src').glob('*.kova')):
    for at, line in enumerate(path.read_text().split('\\n'), 1):
        name = re.match(r'(?:pub )?fn (\\w+)', line)
        seen[name and name[1]] += 1
        found = [code for text, code in codes.items() if text in line] + ['duplicate-function'] * bool(name and seen[name[1]] > 1)
        said += [(code, f'{path}:{at}:1: {level[code == "unused-local"]}[{code}]: planted\\n{line}\\n') for code in found]
if any(code not in ('cannot-check', 'unused-local') for code, _ in said):
    said = [s for s in said if s[0] != 'cannot-check']
print('\\n'.join(text for _, text in said))
sys.exit(any(code != 'unused-local' for code, _ in said))
'''
UNCHECKED, REFUSED = {'gap()': 'cannot-check'}, {'gap()': 'moved'}


def walk(*lines):
    return sg.Func([], 'n', [sg.Node(l) for l in (*lines, 'return 1')], 'fn', False)


GAP, WRONG, FINE = walk('gap()'), walk('wrong()'), walk('fine()')


class PlantedTest(unittest.TestCase):
    def setUp(self):
        self.out = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.said = self.enterContext(contextlib.redirect_stdout(io.StringIO()))

    def kova(self, codes):
        path = self.out / f'kova-{len(list(self.out.glob("kova-*")))}'
        path.write_text(PLANTED % (sys.executable, {'wrong()': 'moved', **codes}))
        path.chmod(0o755)
        return str(path)

    def compare(self, new, old, *funcs):
        got = sf.compare((self.kova(new), self.kova(old)), self.out / 'p', list(funcs))
        return got.verdict, [(i, kind) for i, kind, _, _ in got.finds]

    def judge(self, new, old, *shapes, by=ka.judge):
        args = argparse.Namespace(kova=self.kova(new), against=old and self.kova(old), out=self.out, jobs=1, every=4000, seed=0)
        return by(args, 'planted', list(shapes)) if shapes else by(args)

    def test_a_new_accept_is_a_find(self):
        self.assertEqual(({0: 'accept', 1: 'accept'}, [(0, 'newly accepted')]), self.compare({}, UNCHECKED, GAP, FINE))
        self.assertEqual([(0, 'newly accepted')], self.compare({}, UNCHECKED, GAP, WRONG)[1])  # hidden beside an error
        self.assertEqual([(0, 'unsafe')], self.compare({}, REFUSED, GAP, FINE)[1])

    def test_a_warning_is_no_find_when_only_one_side_is_asked_again(self):
        warns = {'odd()': 'unused-local'}
        self.assertEqual([(0, 'newly accepted'), (2, 'unsafe')], self.compare(warns, {**warns, **UNCHECKED, 'late()': 'moved'}, GAP, walk('odd()'), walk('late()'))[1])

    def test_what_cannot_be_checked_is_not_accepted(self):
        for old in ({}, UNCHECKED, REFUSED):
            for beside, verdict in ((FINE, 'accept'), (WRONG, 'refuse')):
                self.assertEqual(({0: 'decline', 1: verdict}, []), self.compare(UNCHECKED, old, GAP, beside))

    def test_an_error_of_the_kit_ends_the_run(self):
        kit = {'pub fn mk_s(': 'duplicate-function'}
        for new, old in ((kit, {}), ({}, kit)):
            with self.assertRaisesRegex(SystemExit, 'belongs to no function'):
                self.compare({**UNCHECKED, **new}, old, GAP, FINE)
        with self.assertRaisesRegex(SystemExit, 'kit itself'):
            sf.check_kit(self.kova(kit))

    def run_random(self, new, old):
        """`run` on a few random functions: its exit status and what it saved for `sanitize`."""
        args = argparse.Namespace(kova=(self.kova(new), self.kova(old)), out=self.out, only='', jobs=2, seed=0, count=60, size=30, repair=1, change=1, keep=1, pick=False, known=None)
        status = sf.run(args)
        return status, [sf.text_of(sg.Func.unpacked(json.loads(l)), 'walk') for l in (self.out / 'valid.jsonl').read_text().splitlines()]

    def test_a_run_reports_and_saves_new_accepts(self):
        status, saved = self.run_random({}, {'grow_s(mut': 'cannot-check'})
        self.assertEqual(1, status)
        self.assertRegex((self.out / 'new.txt').read_text(), r'##### newly accepted \| \w+')
        self.assertGreater(sum('grow_s(' in text for text in saved), 1)

    def test_a_run_without_new_accepts_is_clean(self):
        self.assertEqual(0, self.run_random({'grow_s(mut': 'cannot-check'}, {})[0])

    def test_known_answers_reports_a_wrong_accept(self):
        self.assertTrue(self.judge({}, None, ('gap', False, GAP), ('wrong', False, WRONG)))
        self.assertIn('UNSAFE, ACCEPTED, 1', self.said.getvalue())

    def test_known_answers_reports_an_accept_nobody_can_judge(self):
        self.assertTrue(self.judge({}, UNCHECKED, ('gap', None, GAP), ('wrong', False, WRONG)))
        self.assertIn('NEWLY ACCEPTED, NOT KNOWN, 1', self.said.getvalue())

    def test_known_answers_counts_what_cannot_be_checked_apart(self):
        for beside in (('fine', True, FINE), ('wrong', False, WRONG)):
            self.assertFalse(self.judge(UNCHECKED, None, ('gap', False, GAP), beside))
            self.assertIn("'right': 1", self.said.getvalue())
            self.assertIn("'given up, to be refused': 1", self.said.getvalue())

    def test_a_run_that_decided_nothing_fails(self):
        self.assertTrue(self.judge({'gap()': 'cannot-check'}, None, ('gap', True, GAP)))
        self.assertIn('DECIDED TOO FEW', self.said.getvalue())
        self.assertEqual(1, self.run_random({'t: u64 = 0': 'cannot-check'}, {'t: u64 = 0': 'cannot-check', 'grow_s(mut': 'moved'})[0])
        self.assertIn('DECIDED TOO FEW: ', self.said.getvalue())

    def test_a_run_whose_programs_are_all_refused_fails(self):
        """Then the generator or the kit writes nonsense: both compilers agree on every program, and none proves anything."""
        for valid in (False, 'either'):
            self.assertTrue(self.judge({'gap()': 'unknown-function'}, None, ('gap', valid, GAP)))
            self.assertIn('NONSENSE, 1', self.said.getvalue())
        self.assertEqual(1, self.run_random({'t: u64 = 0': 'moved'}, {'t: u64 = 0': 'moved', 'grow_s(mut': 'moved'})[0])
        self.assertIn(' 0 of them accepted by both', self.said.getvalue())

    def test_a_program_that_does_not_run_to_its_end_is_a_fault(self):
        got = sf.given(self.kova({}), self.out / 'p', [FINE, None], ['--release'])  # this compiler runs no test
        self.assertEqual(['no result: it printed nothing', None], got)
        for view, copy, said in ((got[0], got[0], 'NO RESULT'), ('killed by signal 11', 'killed by signal 11', 'NO RESULT'), ('got 1', got[0], 'the copy is refused'),
                                 ('got 1', None, 'nothing to copy'), ('got 1', 'got 2', 'WRONG VALUE'), ('got 1', 'got 1', 'right')):
            self.assertEqual(said, sf.against_copy(view, copy))

    def test_a_twin_that_only_kova_accepts_is_no_judge(self):
        for old, kind in ((REFUSED, 'ACCEPTED, THE REFERENCE REFUSES'), (UNCHECKED, 'NEWLY ACCEPTED')):
            self.assertTrue(self.judge({}, old, ('gap', GAP, walk('gap()', 'gap()'), False), by=lambda *a: ka.judge_by_twin(*a, 'either')))
            self.assertIn(kind, self.said.getvalue())

    def test_a_view_that_shows_another_value_is_reported(self):
        """The checker accepts it and nothing crashes: only the value shows that the view lies in a frame that has ended."""
        one = next(ka.lent_shapes())
        for shown, sanitized, bad in (('1', [], False), ('7', [], True), ('1', [dict(kind='sanitizer', text='stack-use-after-return', program='')], True)):
            with mock.patch.object(sf, 'given', lambda kova, package, funcs, flags: [shown if f.lent else '1' for f in funcs]), \
                    mock.patch.object(sf, 'execute', lambda job: (0, {'ran': 1}, sanitized)), mock.patch.object(ka, 'lent_shapes', lambda: [one]):
                self.assertEqual(bad, self.judge({}, None, by=ka.PARTS['lent']))
        self.assertIn('##### WRONG VALUE', self.said.getvalue())
        self.assertIn('##### SANITIZER', self.said.getvalue())

    def test_the_c_records_give_real_answers(self):
        """Their files share one module, so a name that is there twice would hide what can't be checked in all of them."""
        self.assertFalse(self.judge({'spawn four()': 'cannot-check'}, None, by=ka.judge_c))
        self.assertIn('given up', self.said.getvalue())


if __name__ == '__main__':
    unittest.main()
