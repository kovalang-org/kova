"""Other-target smoke test: flags, the bar and the report."""

import unittest

import targets


def sample(lane, cpu, rss=1024):
    return dict(lane=lane, cpu_us=cpu, max_rss_kib=rss)


def receipt(runtime, x86_runtime):
    return dict(date='2026-01-01T00:00:00+00:00', git='0' * 40, reps=1, load_start=[1, 1, 1], load_end=[1, 1, 1],
                not_measured=['perf counters'], runtime=runtime, build={},
                host=dict(target='linux-aarch64', cpu='cpu', cpus=1, memory_gib=1, os='os', kernel='k', page_size=4096),
                x86=dict(source=dict(receipt='r', date='2026-01-01', git='1' * 40, host='x86'), runtime=x86_runtime,
                         build={}))


class TargetsTest(unittest.TestCase):
    def test_c_flags_drop_only_the_x86_baseline(self):
        self.assertNotIn('-march=x86-64', targets.c_flags('nbody'))
        self.assertIn('-ffp-contract=off', targets.c_flags('nbody'))
        self.assertEqual(targets.c_flags('sort'), list(targets.inputs.REL_CFLAGS))

    def test_bar_is_fifteen_percent_over_the_x86_ratio(self):
        r = receipt({'sort-main': dict(samples=[sample('release', 115), sample('c', 100), sample('go', 99)],
                                       errors={'rust': 'not installed'})},
                    {'sort-main': dict(release=dict(cpu_us=100), c=dict(cpu_us=100), go=dict(cpu_us=100),
                                       rust=dict(cpu_us=100))})
        found = {(tier, ref): verdict for _, tier, ref, _, _, verdict in targets.verdicts(r)}
        self.assertEqual(found[('release', 'c')], 'within')
        self.assertEqual(found[('release', 'go')], 'outside')
        self.assertEqual(found[('release', 'rust')], 'not measured: not installed')
        self.assertNotIn(('dev', 'c'), found)  # neither host measured it
        self.assertIn('| release | Go | 0 | 1 | 0 |', targets.render(r))

    def test_variable_work_row_reads_per_operation(self):
        self.assertEqual(targets.cpu('lox/zoo_batch/smoke', dict(cpu_us=0.27)), '0.2700 µs/op')
        self.assertEqual(targets.cpu('nbody-main', dict(cpu_us=264000)), '264.0 ms')


if __name__ == '__main__':
    unittest.main()
