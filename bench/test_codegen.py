import contextlib
import io
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import codegen


class Comparison(unittest.TestCase):
    def result(self, ratios, shadows):
        programs = dict(self=['self/dev', 'self/check'], other=['other'])
        packages = {name: dict(lanes={lane: dict(bytes=100) for lane in ('before', 'change', 'shadow')})
                    for name in programs}
        rows = {}
        for key, values in ratios.items():
            rows[key] = [[dict(lane=lane, cpu_us=100 if key.startswith('self/') else cpu, process_us=cpu,
                               **{'cycles:u': cpu, 'instructions:u': 100})
                          for lane, cpu in [('change', value), ('shadow', shadow), ('before', 100)]]
                         for value, shadow in zip(values, shadows, strict=True)]
        with patch.object(codegen, 'PROGRAMS', programs), contextlib.redirect_stdout(io.StringIO()) as output:
            codegen.report(rows, packages)
        return output.getvalue()

    def test_median_then_one_vote_each_and_driver_only(self):
        text = self.result({'self/dev': [80, 1, 80], 'self/check': [80, 80, 80], 'other': [125, 125, 125]},
                           [100, 100, 100])
        self.assertRegex(text, r'self +-20\.00 .*clear')
        self.assertRegex(text, r'equal programs +\+0\.00 ')
        self.assertRegex(text, r'worst CPU: other +\+25\.00 ')

    def test_no_clear_gain_when_a_control_or_a_position_can_explain_it(self):
        text = self.result({'self/dev': [95, 95, 95], 'self/check': [95, 95, 95], 'other': [65, 65, 110]},
                           [100, 115, 100])
        self.assertRegex(text, r'self/dev .*±15\.00')
        self.assertNotRegex(text, r'(self/dev|other) .*clear')

    def test_resolution_includes_movement_toward_zero_and_control(self):
        text = self.result({'self/dev': [95, 95, 95], 'self/check': [95, 95, 95], 'other': [80, 90, 100]},
                           [100, 100, 100])
        self.assertRegex(text, r'other +-10\.00 .*± 0\.00 +10\.00 .*no result')

    def test_self_uses_six_triples_and_only_the_requested_layout(self):
        from types import SimpleNamespace
        prep = dict(rows={key: dict(package='self') for key in codegen.PROGRAMS['self']},
                    layouts=[{'self': dict(lanes=dict(before={}, change={}, shadow={}))} for _ in range(3)],
                    fixtures='.')
        args = SimpleNamespace(step='self', seed=1, smoke=False, reps=1, out=Path('out'))
        result = dict(errors={}, excluded={}, samples=[])
        with patch.object(codegen, 'verify'), patch.object(codegen.bench, 'measure') as measure, \
                patch.object(codegen, 'disable_thp') as disable, patch.object(codegen, 'page_usage'), \
                patch.object(codegen.bench, 'EVENTS', ()), \
                patch.object(codegen.bench, 'read', side_effect=[prep, result, result]):
            codegen.run(args)
        disable.assert_called_once()
        self.assertEqual(measure.call_count, 2)
        for call in measure.call_args_list:
            self.assertEqual(call.args[0], Path('out/1'))
            self.assertEqual(call.args[2]['reps'], 6)
            self.assertTrue(call.args[3]['rows'][call.args[1]]['process_log'])
            self.assertEqual(list(call.args[3]['packages']['self']['lanes']), ['change', 'shadow', 'before'])

    def test_page_usage_shows_changes_within_a_lane(self):
        samples = [dict(lane=lane, minflt=n, majflt=0, sys_us=n * 2)
                   for lane in ('before', 'change', 'shadow') for n in (16000, 160000)]
        with contextlib.redirect_stdout(io.StringIO()) as output:
            codegen.page_usage('self/check', 2, samples)
        self.assertIn('shadow 16000..160000/0..0 32..320', output.getvalue())

    def test_generated_self_cache_keys_profile_contents(self):
        with TemporaryDirectory() as directory, patch.object(codegen.inputs, 'logged') as build, \
                patch.object(codegen.verify_switch, 'bind_driver'), \
                patch.object(codegen.verify_switch, 'seal', return_value='seal'):
            root = Path(directory)
            producer = root / 'install/bin/kova'
            producer.parent.mkdir(parents=True)
            producer.touch()
            runtime = root / 'runtime'
            (runtime / 'snapshot').mkdir(parents=True)
            for name in ('driver', 'seal'):
                (runtime / 'snapshot' / name).touch()
            profile = root / 'new.profile'
            profile.write_text('first')
            args = producer, runtime, root, {}
            base = codegen.generated(*args)
            first = codegen.generated(*args, profile)
            self.assertNotEqual(base, first)
            self.assertEqual(build.call_args.kwargs['env']['KOVA_INTERNAL_LAYOUT_PROFILE'], str(profile))
            self.assertEqual(codegen.generated(*args, profile), first)
            profile.write_text('second')
            self.assertNotEqual(codegen.generated(*args, profile), first)
            self.assertEqual(build.call_count, 3)

    def test_substituted_input_is_refused(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            (root / 'dense_cells.bin').write_bytes(b'not the recording')
            with self.assertRaisesRegex(ValueError, 'SHA-256 mismatch'):
                codegen.verify(root)
