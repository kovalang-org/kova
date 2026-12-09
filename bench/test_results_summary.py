"""The published summary depends only on the published full receipt."""

import unittest

from build_cost import selected_samples
from results_summary import BENCH, LATEST, read_receipt, render


class ResultsSummaryTest(unittest.TestCase):
    def test_published_summary_matches_receipt(self):
        self.assertEqual(render(read_receipt(LATEST)), (BENCH / 'RESULTS.md').read_text())

    def test_holdout_shows_handwritten_c_ratio_without_raytrace(self):
        data = read_receipt(LATEST)
        data['config']['reps'] = 1
        data['prepare']['rows'] = {'nbody-main': {'package': 'nbody'}}
        data['prepare']['packages'] = {'nbody': {'errors': {}}}
        samples = [dict(lane=lane, cpu_us=cpu, max_rss_kib=1024, series=0, round=0)
                   for lane, cpu in [('native', 2000), ('c-handwritten', 1000)]]
        data['results'] = {'nbody-main': dict(samples=samples, errors={}, spread=[{}])}
        self.assertIn('| `nbody-main` | 2.00 ms | — | — | — | 2.000× |', render(data))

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
