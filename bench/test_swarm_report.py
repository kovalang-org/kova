"""The worktree-swarm report renders a receipt's memory columns, old receipts without sampled process memory
included, and the sampler keeps the peak of the parts' sum and of each part."""

from pathlib import Path
import sys
import tempfile
from threading import Event
import unittest

sys.path.append(str(Path(__file__).resolve().parent / 'build_compare'))
from swarm import PROCESS, sample  # noqa: E402
from swarm_report import MIB, S, headline, lifecycle  # noqa: E402


def phase(op, peak, process):
    out = dict(tasks=[dict(end_ns=2 * S, ops=[dict(op=op, edit=0, kind='first', wall_ns=S, user_us=10**6,
                                                   sys_us=0, max_rss_kib=1)])], wall_ns=2 * S, peak_bytes=peak * MIB)
    if process is not None:
        out['process_peak_bytes'] = process * MIB
    return out


def receipt(process):
    """Kova and Rust at 1k, K=1: group peaks of 100 and 300 MiB, process memory peaks `process[lane]` MiB (None: not
    sampled)."""
    usage = dict(sources=dict(bytes=MIB, blocks=MIB), tool=dict(bytes=MIB, blocks=MIB))
    cells = [dict(lane=lane, size='1k', k=1, seed=1, loop='build', round=0, dev=phase('build', peak, process[lane]),
                  release=phase('release', peak, process[lane]),
                  disk=dict(repo=usage, machine=dict(start=None, setup=None, dev=None, release=None),
                            worktrees=[dict(dev=usage, release=usage)]))
             for lane, peak in (('kova', 100), ('rust', 300))]
    return dict(loop='build', lanes=['kova', 'rust'], sizes=['1k'], widths=[1], cells=cells,
                lines={'1k': dict(kova=1000, go=1000, rust=1000)},
                machine=dict(cpu='CPU', cpus=list(range(12))), tools=dict(go='go', rustc='rustc', repo_head='0' * 40))


class SwarmReportTest(unittest.TestCase):
    def test_process_peak_beside_group_peak_with_ratio(self):
        data = receipt(dict(kova=40, rust=50))
        self.assertIn('| Rust | 2.000 · 1.000× | 1,800 · 1.000× | 1.000 · 1.000× | 300.000 · 3.000× | '
                      '50.000 · 1.250× |', headline(data, '1k', 1))
        dev, release = lifecycle(data, '1k')
        for table in dev, release:
            self.assertIn('| Group peak MiB | Group peak process memory MiB |', table)
            self.assertIn('| 300.000 [300.000, 300.000] · 3.000× | 50.000 [50.000, 50.000] · 1.250× |', table)

    def test_receipt_without_process_peak_renders_a_dash(self):
        data = receipt(dict(kova=None, rust=None))
        self.assertIn('| 300.000 · 3.000× | — |', headline(data, '1k', 1))
        for table in lifecycle(data, '1k'):
            self.assertIn('| 300.000 [300.000, 300.000] · 3.000× | — |', table)

    def test_sampler_keeps_the_highest_sum_of_one_read_and_each_part(self):
        peaks, stop = dict.fromkeys(('total', *PROCESS), 0), Event()
        stop.set()  # one read per call, then stop
        with tempfile.TemporaryDirectory() as tmp:
            stat = Path(tmp) / 'memory.stat'
            # Page cache (`file`, of which `shmem` is part) and slab stay out; `shmem` counts.
            for anon, shmem in (10, 0), (4, 6):
                stat.write_text(f'anon {anon}\nfile 900\nkernel_stack 1\npagetables 2\nshmem {shmem}\nslab 50\n')
                sample(stat, stop, peaks)
        # The parts peak in different reads: the total is the highest sum of one read, not the parts' peaks added.
        self.assertEqual(peaks, dict(total=13, anon=10, shmem=6, kernel_stack=1, pagetables=2))


if __name__ == '__main__':
    unittest.main()
