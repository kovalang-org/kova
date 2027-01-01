"""The published summary depends only on the published full receipt."""

import unittest

from build_cost import selected_samples
from results_summary import BENCH, LATEST, published, read_receipt, render


class ResultsSummaryTest(unittest.TestCase):
    def test_published_summary_matches_receipt(self):
        self.assertEqual(published(), (BENCH / 'RESULTS.md').read_text())

    def test_full_receipt_with_one_round_long_rows_and_no_matched_c(self):
        # The published receipt with two long rows reread as --full's rounds, and matched C, which --full leaves out,
        # removed: the same tables, a header that names the rounds.
        full, data = read_receipt(LATEST), read_receipt(LATEST)
        for key, reps in (('lox/fib/full', 2), ('loc/200000', 1)):
            last = len(full['results'][key]['spread']) - 1
            for r in (data, full):
                r['results'][key].update(reps=reps, samples=[s for s in r['results'][key]['samples']
                                                             if s['series'] == last and s['round'] < reps])
        for package in data['prepare']['packages'].values():
            package['lanes'].pop('matched', None)
        for result in data['results'].values():
            result['samples'] = [s for s in result['samples'] if s['lane'] != 'matched']
        expected, text = render(full).split('\n\n'), render(data).split('\n\n')
        self.assertIn("Medians of 3 runtime (2 for Lox's full inputs, 1 for `loc/200000`) and 1 build round.", text[3])
        self.assertEqual(text, expected)

    def test_holdout_shows_handwritten_c_ratio_without_raytrace(self):
        data = read_receipt(LATEST)
        data['config']['reps'] = 1
        data['prepare']['rows'] = {'nbody-main': {'package': 'nbody'}}
        lanes = {'native': {}, 'c-handwritten': {}}
        data['prepare']['packages'] = {'nbody': dict(lanes=lanes, errors={}, excluded={}, cached={})}
        samples = [dict(lane=lane, cpu_us=cpu, max_rss_kib=1024, series=0, round=0)
                   for lane, cpu in [('native', 2000), ('c-handwritten', 1000)]]
        data['results'] = {'nbody-main': dict(samples=samples, errors={}, excluded={}, spread=[{}])}
        self.assertIn('| `nbody-main` | 2.00 ms | — | — | — | 2.000× |', render(data))

    def test_only_a_declared_missing_port_can_render_as_a_dash(self):
        data = read_receipt(LATEST)
        key = 'shortest_paths/std'
        excluded = {'c-handwritten': 'C has no standard priority queue'}
        data['config']['reps'] = 1
        data['prepare']['rows'] = {key: dict(package='shortest_paths', excluded=excluded)}
        lanes = {'native': {}, 'c-handwritten': {}}
        data['prepare']['packages'] = {'shortest_paths': dict(lanes=lanes, errors={}, excluded={}, cached={})}
        sample = dict(lane='native', cpu_us=2000, max_rss_kib=1024, series=0, round=0)
        data['results'] = {key: dict(samples=[sample], errors={}, excluded=excluded, spread=[{}])}
        self.assertIn('| `shortest_paths/std` | 2.00 ms | — | — | — | — |', render(data))
        lanes['go'] = {}
        with self.assertRaisesRegex(ValueError, 'incomplete runtime'):
            render(data)
        del lanes['go']
        del data['prepare']['rows'][key]['excluded']
        with self.assertRaisesRegex(ValueError, 'incomplete runtime'):
            render(data)

    def test_checks_off_lane_shows_beside_kova(self):
        data = read_receipt(LATEST)
        data['config']['reps'] = 1
        data['prepare']['rows'] = {'int_loops/dot': {'package': 'int_loops'}}
        lanes = {'native': {}, 'kova-unchecked': {}, 'c-handwritten': {}}
        data['prepare']['packages'] = {'int_loops': dict(lanes=lanes, errors={}, excluded={}, cached={})}
        samples = [dict(lane=lane, cpu_us=cpu, max_rss_kib=1024, series=0, round=0)
                   for lane, cpu in [('native', 3000), ('kova-unchecked', 2000), ('c-handwritten', 1000)]]
        data['results'] = {'int_loops/dot': dict(samples=samples, errors={}, excluded={}, spread=[{}])}
        text = render(data)
        self.assertIn('| Workload / input | Kova CPU | Kova checks off | Kova via C | Go | Rust |', text)
        self.assertIn('| `int_loops/dot` | 3.00 ms | 1.500× | — | — | — | 3.000× |', text)
        self.assertIn('**Kova checks off** is the same Kova program', text)

    def test_frontend_render_has_one_runtime_row_and_phase_detail(self):
        data = read_receipt(LATEST)
        data['config']['reps'] = 1
        data['prepare']['rows'] = {'frontend': {'package': 'frontend'}}
        lanes = {'native': {}, 'zig': {}}
        data['prepare']['packages'] = {'frontend': dict(lanes=lanes, errors={}, excluded={}, cached={})}
        samples = [dict(lane=lane, cpu_us=whole * 1000, max_rss_kib=1024, series=0, round=0,
                        phase_ns=dict(lex=1_000_000, parse=2_000_000, format=1_000_000, whole=whole * 1_000_000))
                   for lane, whole in [('native', 10), ('zig', 5)]]
        data['results'] = {'frontend': dict(samples=samples, errors={}, excluded={}, spread=[{}])}
        text = render(data)
        self.assertIn('| `frontend` | 10.00 ms | — | — | — | 2.000× |', text)
        self.assertIn('| Kova | 1.00 | 2.00 | 1.00 | 10.00 |', text)
        self.assertIn('| Zig ReleaseFast | 1.00 | 2.00 | 1.00 | 5.00 |', text)

    def test_edit_mark_follows_kova_via_c_figures(self):
        data = read_receipt(LATEST)
        prep = data['prepare']
        # lru has Kova via C figures, raytrace none: only lru's edit is marked and listed.
        for name in ('lru', 'raytrace'):
            prep['packages'][name]['source_changed'] = prep['build_rows'][name]['source_changed'] = \
                f'source changed since capture: main.kova ({name} edit (spelled))'
        text = render(data)
        self.assertIn('| `lru-main` † |', text)
        self.assertIn('| `lru` † | release | cold |', text)
        self.assertIn('| `lru` | dev | cold |', text)
        self.assertIn('| `lru` | lru edit (spelled) |', text)
        self.assertIn('| `raytrace-main` |', text)
        self.assertIn('| `raytrace` | release | cold |', text)
        self.assertNotIn('raytrace edit', text)

    def test_unreadable_edit_label_fails(self):
        data = read_receipt(LATEST)
        data['prepare']['packages']['sort']['source_changed'] = 'edited'
        with self.assertRaisesRegex(ValueError, 'unreadable source change label'):
            render(data)

    def test_a_lane_with_a_program_but_no_figure_fails(self):
        # A dash means the lane has no program; a lane that has one but no figure must not render as a dash.
        def runtime(data):
            data['results']['sort-main']['excluded']['go'] = 'not comparable'

        def runtime_rounds(data):
            data['results']['sort-main']['samples'] = [
                s for s in data['results']['sort-main']['samples'] if s['lane'] != 'clang']

        def build(data):
            for rnd in data['build_results']['sort']['release']['1']:
                rnd['samples'] = [s for s in rnd['samples'] if s['lane'] != 'clang']

        for name, change, message in [('runtime', runtime, 'sort-main: incomplete'),
                                      ('runtime_rounds', runtime_rounds, 'sort-main: incomplete'),
                                      ('build', build, 'sort: incomplete release')]:
            with self.subTest(name):
                data = read_receipt(LATEST)
                change(data)
                with self.assertRaisesRegex(ValueError, message):
                    render(data)

    def test_archived_build_baseline_contains_complete_native_series(self):
        baseline = read_receipt(BENCH / 'results/build-baseline.json.gz')
        self.assertEqual(baseline['schema'], 2)
        builds = baseline['build_results']
        self.assertTrue(builds)
        self.assertEqual(builds.keys(), baseline['prepare']['build_rows'].keys())
        reps = baseline['config']['reps']
        for name, tiers in builds.items():
            for tier, widths in tiers.items():
                for width, rounds in widths.items():
                    for cache in ('cold', 'edit'):
                        with self.subTest(name=name, tier=tier, width=width, cache=cache):
                            samples = selected_samples(rounds, 'native', cache, reps)
                            self.assertEqual(len(samples), reps)
                            self.assertTrue(all(s['cpu_us'] > 0 and s['peak_kib'] > 0 for s in samples))

    def test_smoke_is_not_publishable(self):
        with self.assertRaisesRegex(ValueError, 'timed --full'):
            render({'schema': 3, 'mode': 'smoke'})
