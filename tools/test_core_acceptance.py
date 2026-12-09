import unittest

import core_acceptance


class Acceptance(unittest.TestCase):
    def test_all_shape_probes_have_unique_actions_in_both_tiers(self):
        rows = core_acceptance.inventory(None)
        self.assertEqual(len(rows), len(set(rows)))
        self.assertEqual(sum(kind == 'default tests' for _, _, kind, _ in rows), 81 * 2)

    def test_wrong_values_gaps_and_timeouts_fail_instead_of_becoming_coverage_misses(self):
        filters = 'byte_text'
        for bad in ('failed', 'gap', 'timed_out', 'source_rejected', 'unavailable_root'):
            rows = [dict(probe=name, source=source, action=kind, tier=tier, verdict=bad, image=None)
                    for name, source, kind, tier in core_acceptance.inventory(filters)]
            with self.subTest(verdict=bad):
                _, _, failures = core_acceptance.summarize(rows, filters)
                self.assertTrue(failures)

    def test_c_host_must_launch_and_counts_once_not_once_per_export(self):
        image = dict(tier='dev', link='library', built=True, root_keys=['one', 'two'], nonempty_roots=[True, True])
        row = dict(action='C host', tier='dev', status=0, launched=False, image=image)
        self.assertEqual(core_acceptance.passed_roots(row), [])
        self.assertEqual(core_acceptance.passed_roots(dict(row, launched=True)), ['C host'])
        self.assertEqual(core_acceptance.passed_roots(dict(row, launched=True, image=dict(image, built=False))), [])

    def test_only_nonempty_launched_roots_count_for_a_system_test_image(self):
        image = dict(tier='dev', link='system', built=True, root_keys=['one', 'two', 'three'],
                     nonempty_roots=[True, False, True], root_results=['pass', 'pass', 'not_started'])
        row = dict(action='system-linked tests', tier='dev', status=0, image=image)
        self.assertEqual(core_acceptance.passed_roots(row), ['one'])
        self.assertEqual(core_acceptance.passed_roots(dict(row, image=dict(image, link='hosted'))), [])
