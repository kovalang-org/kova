import contextlib
import io
import itertools
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import codegen


# Six check triples, identical executables. Choosing the third as candidate
# used to give a clear -0.29% CPU and cycles on this run.
COPIES = (
    [(2859746, 8998240992), (2863882, 9031298109), (2880576, 9034591344),
     (2855719, 8970344645), (2875578, 9036066986), (2858279, 9044832888)],
    [(2869063, 9024311474), (2879069, 9055470005), (2869037, 9025148848),
     (2864736, 9051242139), (2854870, 9007380344), (2846573, 8989332095)],
    [(2852024, 8997911078), (2867354, 8991370369), (2852510, 8990661319),
     (2861406, 9018447044), (2841198, 8961502786), (2863532, 9007625997)],
)


def layout(copies=COPIES, factor=1):
    return [dict(lane=lane, cpu_us=100, process_us=cpu * scale, **{'cycles:u': cycles * scale, 'instructions:u': 1})
            for lane, series, scale in zip(codegen.LANES, copies, (1, factor, 1)) for cpu, cycles in series]


class Comparison(unittest.TestCase):
    def table(self, rows):
        programs = {'self': [k for k in rows if k.startswith('self/')]}
        if 'other' in rows:
            programs = {'other': ['other'], **programs}
        packages = {name: dict(lanes={lane: dict(bytes=100) for lane in codegen.LANES}) for name in programs}
        with patch.object(codegen, 'PROGRAMS', programs), contextlib.redirect_stdout(io.StringIO()) as output:
            codegen.report(rows, packages)
        return output.getvalue()

    def test_relabelled_copies_and_one_percent_slowdown(self):
        for order in itertools.permutations(COPIES):
            self.assertNotIn('clear', self.table({'self/check': [layout(order)]}))
            self.assertIn('clear loss', self.table({'self/check': [layout(order, 1.01)]}))

    def test_alternating_controls_cannot_cancel(self):
        low, high = codegen.interval([.97] * 6, [.95, 1.05] * 3)
        self.assertLess(low, .93)
        self.assertGreater(high, 1)
        self.assertIsNone(codegen.interval([.9], [1]))

    def test_layout_reversal_and_too_few_triples(self):
        self.assertNotIn('clear', self.table({'self/dev': [layout(factor=x) for x in (.9, .9, 1.1)]}))
        self.assertNotIn('clear', self.table({'self/dev': [layout(factor=.5)[::6]]}))

    def test_mean_of_layouts_then_one_vote_each_and_driver_only(self):
        def fixed(ratio):
            samples = layout([[(100, 100)] * 6] * 3, ratio)
            for s in samples:
                s['cpu_us'] = 125 if s['lane'] == 'change' else 100
            return samples

        text = self.table({'self/dev': [fixed(1), fixed(.8), fixed(.64)], 'self/check': [fixed(.8)] * 3,
                           'other': [fixed(1.25)] * 3})
        self.assertRegex(text, r'self +-10\.56 +-20\.00 ')
        self.assertRegex(text, r'equal programs +\+5\.74 +\+0\.00 ')
        self.assertRegex(text, r'worst CPU: other +\+25\.00 +\+25\.00 ')

    def test_programs_may_have_more_layouts_than_the_compiler(self):
        self.assertEqual([codegen.layout_count(k, 8) for k in ('cost/kova', 'self/dev', 'kjq/group')], [1, 3, 8])
        text = self.table({'self/check': [layout()] * 3, 'other': [layout(factor=x) for x in [1, .5] * 4]})
        self.assertRegex(text, r'other +\+0\.22 .* -29\.14 ')
        self.assertRegex(text, r'equal programs +\+0\.22 ')

    def test_failed_or_missing_lane(self):
        samples = [dict(lane=lane, series=0, round=0) for lane in codegen.LANES]
        for rows, errors in [(samples, {'shadow': 'failed'}), (samples[:-1], {}), (samples[:2] + samples[:1], {})]:
            with self.assertRaisesRegex(ValueError, 'incomplete or failed'):
                codegen.validate('self/dev', dict(samples=rows, errors=errors, excluded={}), 1, 1)

    def test_cost_controls_agree_even_if_candidate_product_differs(self):
        samples = [dict(lane=lane, stdout_sha256='', stderr_sha256='', product_sha256=lane == 'change')
                   for lane in codegen.LANES]
        codegen.check_outputs('cost/kova', samples)
        samples[-1]['product_sha256'] = True
        with self.assertRaisesRegex(ValueError, 'output differs'):
            codegen.check_outputs('cost/kova', samples)

    def test_profile_and_copied_source(self):
        with TemporaryDirectory() as directory, patch.object(codegen, 'bind'):
            root = Path(directory)
            source = root / 'source'
            source.mkdir()
            extra = source / 'extra.kova'

            def compile(cmd, log, cwd, env):
                (log.parent / 'kova').write_bytes((cwd / extra.name).read_bytes())
                log.write_text(Path(env['KOVA_INTERNAL_LAYOUT_PROFILE']).read_text())

            profile = root / 'profile'
            args = root, root / 'producer', root / 'runtime', source, {}, profile
            with patch.object(codegen.inputs, 'logged', compile), patch.object(codegen, 'compiler_env', return_value={}):
                extra.write_bytes(b'one')
                for diagnostic in ('holds no layout profile', 'note: layout profile: 0 of 3 functions'):
                    profile.write_text(diagnostic)
                    with self.assertRaisesRegex(ValueError, 'no functions matched'):
                        codegen.generated(*args)
                profile.write_text('note: layout profile: 2 of 3 functions')
                first = codegen.generated(*args)
                self.assertEqual(first['profile'], '2/3')
                extra.write_bytes(b'two')
                self.assertNotEqual(first['sha256'], codegen.generated(*args)['sha256'])

    def test_substituted_input_is_refused(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'cursor_motion.bin').write_bytes(b'not the recording')
            with self.assertRaisesRegex(ValueError, 'SHA-256 mismatch'):
                codegen.verify(root)
