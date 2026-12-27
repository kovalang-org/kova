"""Checks for the random functions of state_fuzz.py that need no compiler."""

import collections
import contextlib
import io
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import constructs  # noqa: E402
import state_fuzz as sf  # noqa: E402
import state_gen as sg  # noqa: E402


def functions(count, seed=1, only=()):
    r = sf.Random(seed)
    return [sg.Gen(r, only=only).function() for _ in range(count)]


def text(func):
    return sf.text_of(func, 'walk0')


class StateFuzzTest(unittest.TestCase):
    def test_a_seed_replays_whatever_the_hash_seed(self):
        def generate(hash_seed):
            code = ('import test_state_fuzz as t; r = t.sf.Random(9); fs = t.functions(60); '
                    'print([t.text(t.sg.change(f, fs[0], r)[0]) for f in fs])')
            return subprocess.check_output([sys.executable, '-B', '-c', code], cwd=Path(__file__).resolve().parent,
                                           env=dict(os.environ, PYTHONHASHSEED=hash_seed))
        self.assertEqual(generate('1'), generate('2'))

    def test_a_saved_function_reads_back(self):
        for f in functions(60):
            self.assertEqual(text(f), text(sg.Func.unpacked(f.packed())))

    def test_a_copy_without_names_uses_the_places(self):
        f = functions(1)[0]
        N = sg.Node
        f.body = [N('let k7: List<Named> = g1.kids'), N('let m2: mut String = mut g1.duo.a'), N('let m3: mut String = mut m2'),
                  N('if n > 1 {', [N('m3.* = "${m3} x"'), N('m3->append(k7[0].name)')]), N('let u4: u64 = g1.count'), N('return u4')]
        g = sf.nameless(f)
        self.assertEqual([n.text for n in g.body], ['if n > 1 {', 'let u4: u64 = g1.count', 'return u4'])
        self.assertEqual([n.text for n in g.body[0].kids], ['g1.duo.a = "${g1.duo.a} x"', 'g1.duo.a->append(g1.kids[0].name)'])
        self.assertIn('m3.* = ', text(f))
        f.params, f.body = [('d2', 'mut')], [N('let d9: mut Duo = mut d2'), N('d9.* = mk_d(1)'), N('return d9.a.len()')]
        self.assertEqual([n.text for n in sf.nameless(f).body], ['d2.* = mk_d(1)', 'return d2.a.len()'])

    def test_a_copy_keeps_read_only_names_that_change_borrowing(self):
        N = sg.Node

        def left(let, use):
            f = functions(1)[0]
            f.params, f.body = [('g1', 'mut')], [N(let), N('if n > 1 {', [N(use)])]
            g = sf.nameless(f)
            return g is None or g.body[0].text == let
        item, whole = 'let s2: String = g1.kids[0].name', 'let g2: Nest = g1'
        for let, use in ((item, 'd3 = Duo{ a: s2, b: s2 }'), (item, 'd3 = Duo{ a: "a", b: s2 }'),
                         (whole, 'd3 = Duo{ a: g2.duo.b, b: "b" }'), (whole, 'd3 = Duo{ a: g2.kids[0].name, b: "b" }'),
                         (whole, 'd3 = Duo{ a: g2.items[0], b: "b" }'), ('let q2: ?String = g1.deep.text', 't += rd_s(q2 ?? s1)')):
            self.assertTrue(left(let, use), use)
        for let, use in ((item, 't += rd_s(s2)'), (item, 'd3 = Duo{ a: s2.clone(), b: "b" }'), (item, 'd3 = Duo{ a: own s2, b: "b" }'),
                         (item, 'y3 = Cell.Pair{ who: s2, at: 1 }'), (item, 't += rd_s(q3 ?? s2)'),
                         (whole, 'd3 = Duo{ a: g2.items[0].clone(), b: "b" }'),
                         ('let q2: mut ?String = mut g1.deep.text', 't += rd_s(q2 ?? s1)'),
                         ('let s2: mut String = mut g1.kids[0].name', 'd3 = Duo{ a: s2, b: "b" }'), (item, 'l4->push(s2)')):
            self.assertFalse(left(let, use), use)

    def test_a_copy_of_a_given_view_is_an_owner(self):
        N = sg.Node
        f = sg.Func([('g1', 'read')], 'r in g1!', [N('if n > 1 {', [N('return Fail.Bad')]), N('return look(g1.kids[0])')])
        g = sf.copied(f)
        self.assertEqual(('r!', 'return (look(g1.kids[0])).clone()', 'return Fail.Bad'), (g.result, g.body[1].text, g.body[0].kids[0].text))
        self.assertEqual(sf.printed(f, 'walk0')[-6:], sf.printed(g, 'walk0')[-6:])

    def test_a_copy_has_no_call_that_hands_out_a_place(self):
        """A null read through one was taken as present, and what an assignment through one reads was read after it."""
        N = sg.Node
        lines = lambda *text: [n.text for n in sf.copied(sg.Func([('g1', 'mut')], 'n', [N(l) for l in text])).body]
        self.assertEqual(['let u5: ?u64 = g1.at', 'chg_u(mut slot(mut g1.at))'], lines('let u5: ?u64 = slot(mut g1.at)', 'chg_u(mut slot(mut g1.at))'))
        self.assertEqual(['let ti99: Tile = passed(look(g1.board.one))', 'g1->cleared().tile = ti99'], lines('g1->cleared().tile = look(g1.board.one)'))

    def test_a_program_for_a_release_build_uses_all_it_is_given(self):
        kept = sf.kept(sg.Func([('g1', 'mut'), ('q2', 'read'), ('u3', 'mut')], 'n', [sg.Node('return 1')]))
        self.assertEqual('if n > 999 && g1->chg() + chg_u(mut u3) > 0 {', kept.body[0].text)

    def test_a_panic_is_the_same_in_a_function_and_its_copy(self):
        view, copy = (f'      panic: t\n        in {name} src/m0.test.kova:{at}\n        in test "run8" src/m0.test.kova:9\n      seed: {at}\n'
                      for name, at in (('walk33', 4), ('walk0 ', 5)))
        self.assertEqual(re.sub(sf.WHERE, '', view), '      panic: t\n')
        self.assertEqual(sf.against_copy(re.sub(sf.WHERE, '', view), re.sub(sf.WHERE, '', copy)), 'right')

    def test_functions_give_views_that_are_addresses(self):
        """One path gives a place, another a new value: such a view must not lie in the function's own frame."""
        both = 0
        for f in functions(1500, only=('lent',)):
            if f.lent in sg.ADDRESSED:
                said = [n.text for kids, _ in sg.blocks(f) for n in kids]
                for name in (m[1] for text in said if (m := re.fullmatch(r'(?:return|yield) (\w+)', text))):
                    given = [text.split(' = ', 1)[1] for text in said if text.startswith(name + ' = ')]
                    both += len(given) > 1 and any(g in sg.LENT[f.lent] for g in given) and not all(g in sg.LENT[f.lent] for g in given)
        self.assertGreater(both, 20)

    def test_steps_leave_the_function_they_start_from(self):
        r = sf.Random(4)
        some = functions(30)
        before = [text(f) for f in some]
        for f in some:
            sg.change(f, some[0], r)
            sf.smaller(f)
        self.assertEqual(before, [text(f) for f in some])

    def test_a_type_is_no_name(self):
        f = functions(1)[0]
        f.params, f.body = [('u1', 'mut')], [sg.Node('t += u64(u1 ?? 1)')]
        self.assertEqual(['u1'], sg.names_in(f))

    def test_tidy_drops_a_name_used_in_its_own_value(self):
        f = functions(1)[0]
        f.params, f.body = [('g1', 'read')], [sg.Node('var g2: Nest = mk_g(g2.count)'), sg.Node('fuel = step(fuel)'), sg.Node('t += g1.rd()')]
        self.assertEqual(['var fuel: u64 = 0', 'fuel = step(fuel)', 't += g1.rd()'], [n.text for n in sg.tidy(f).body])

    def test_tidy_and_used_keep_every_construct(self):
        r, count = sf.Random(3), collections.Counter()
        for f in functions(1500):
            constructs.cover(count, 'valid', sf.text_of(sg.used(sg.tidy(f), r), 'walk', test=False))
        for what in constructs.PATTERNS:
            with self.subTest(what):
                self.assertGreater(count['valid', what, what], 5)

    def test_a_missing_construct_is_named(self):
        count, said = collections.Counter(), io.StringIO()
        constructs.cover(count, 'valid', 'let s1: String\nif flag(n) {\n    s1 = w2.a\n}\nlet w2: mut Duo = mut d3\ngrow_s(mut d3.b, s1)\n')
        self.assertEqual(1, count['valid', 'late let through a writable name', 'view beside a change of its owner'])
        with tempfile.TemporaryDirectory() as out, contextlib.redirect_stdout(said):
            constructs.report(count, Path(out), floor=1, sides=('valid',))
        self.assertRegex(said.getvalue(), r'NEVER decided.*\n  never: \S')

    def test_every_construct_can_be_asked_for(self):
        for construct in sg.CONSTRUCTS:
            with self.subTest(construct):
                self.assertEqual(20, len({text(f) for f in functions(20, only=(construct,))}))

    def test_a_refused_statement_goes_and_the_rest_stays(self):
        kids = [sg.Node('let s0 = mk_s(n)'), sg.Node('if n > 1 {', [sg.Node('t += 1'), sg.Node('t += 2')]), sg.Node('return t')]
        f = functions(1)[0].copy()
        f.body = kids
        left = sf.shrunk(f, {id(kids[1].kids[0])})
        self.assertEqual(['let s0 = mk_s(n)', 'if n > 1 {', 'return t'], [n.text for n in left.body])
        self.assertEqual(['t += 2'], [n.text for n in left.body[1].kids])

    def test_a_known_cause_needs_both_patterns(self):
        path = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'known.tsv'
        path.write_text('signature\tprogram\tlane\tcause\n^unsafe .* -> moved\tfor let\tcontrol\ta loop\n')
        (sign, program, cause), = sf.known_causes(path)
        self.assertTrue(sign.search('unsafe x | moved -> moved') and program.search('n\nfor let x = s {'))
        self.assertEqual('control: a loop', cause)


if __name__ == '__main__':
    unittest.main()
