"""The worktree-swarm report renders a receipt's memory columns, old receipts without sampled process memory
included, its retried worktree adds and its failed steps; the sampler keeps the peak of the parts' sum and of each
part; a worktree add is retried a bounded number of times; a failed step names itself and stops a task."""

import os
from pathlib import Path
import shutil
import sys
import tempfile
from threading import Event
from types import SimpleNamespace
import unittest
from unittest import mock

sys.path.append(str(Path(__file__).resolve().parent / 'build_compare'))
import swarm  # noqa: E402
from swarm import PROCESS, WORKTREE_TRIES, sample, task  # noqa: E402
from swarm_report import MIB, S, failures, headline, lifecycle  # noqa: E402


def phase(op, peak, process, retries=None):
    ops = [dict(op=op, edit=0, kind='first', wall_ns=S, user_us=10**6, sys_us=0, max_rss_kib=1)]
    if retries is not None:  # receipts from before worktree adds were retried have no retry count
        ops.insert(0, dict(op='worktree', edit=None, kind=None, wall_ns=0, user_us=0, sys_us=0, max_rss_kib=1,
                           retries=retries))
    out = dict(tasks=[dict(end_ns=2 * S, ops=ops)], wall_ns=2 * S, peak_bytes=peak * MIB)
    if process is not None:
        out['process_peak_bytes'] = process * MIB
    return out


def receipt(process, retries=dict(kova=None, rust=None)):
    """Kova and Rust at 1k, K=1: group peaks of 100 and 300 MiB, process memory peaks `process[lane]` MiB (None: not
    sampled), the worktree add retried `retries[lane]` times (None: no count)."""
    usage = dict(sources=dict(bytes=MIB, blocks=MIB), tool=dict(bytes=MIB, blocks=MIB))
    cells = [dict(lane=lane, size='1k', k=1, seed=1, loop='build', round=0, dev=phase('build', peak, process[lane], retries[lane]),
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

    def test_retried_worktree_adds_get_a_line_under_the_table(self):
        line = 'Rust at K=1: 1 of 1 worktree adds retried (2 retries), on the task\'s clock.'
        data = receipt(dict(kova=40, rust=50), dict(kova=0, rust=2))
        dev, _ = lifecycle(data, '1k')
        self.assertIn('|\n\n' + line, dev)
        self.assertIn(line.replace(' at K=1', ''), headline(data, '1k', 1))
        for counts in dict(kova=0, rust=0), dict(kova=None, rust=None):
            data = receipt(dict(kova=40, rust=50), counts)
            self.assertNotIn('retried', lifecycle(data, '1k')[0] + headline(data, '1k', 1))

    def test_worktree_add_retries_then_fails_with_the_last_error(self):
        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(swarm, 'WORKTREE_BACKOFF', 0):
            tmp = Path(tmp)
            # Fails once after making a partial directory, which the retry removes; then succeeds.
            script = 'if [ -e "$1.failed" ]; then mkdir "$1"; else touch "$1.failed"; mkdir "$1"; exit 128; fi'
            op = dict(op='worktree', argv=['sh', '-c', script, 'sh', str(tmp / 'wt')], cwd=tmp)
            [record] = task([op], {}, tmp / 'log')
            self.assertEqual((record['op'], record['retries']), ('worktree', 1))
            self.assertEqual((tmp / 'log').read_text().count('$ sh -c'), 2)
            op = dict(op='worktree', argv=['sh', '-c', 'exit 7', 'sh', str(tmp / 'never')], cwd=tmp)
            with self.assertRaisesRegex(ValueError, 'exited 7'):
                task([op], {}, tmp / 'log')
            self.assertEqual((tmp / 'log').read_text().count("exit 7"), WORKTREE_TRIES)

    def test_a_failed_step_is_named_and_a_stopped_task_ends(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            ok = dict(op='test', argv=['true'], cwd=tmp, edit=3, kind='core')
            bad = dict(ok, argv=['false'], edit=4, kind='leaf')
            with self.assertRaisesRegex(ValueError, 'exited 1') as caught:
                task([ok, bad, ok], {}, tmp / 'log')
            self.assertEqual(caught.exception.step, dict(op='test', edit=4, kind='leaf'))
            self.assertEqual((tmp / 'log').read_text().count('$ '), 2)
            stop = Event()
            self.assertEqual(len(task([ok], {}, tmp / 'log', stop)), 1)
            stop.set()
            self.assertIsNone(task([ok], {}, tmp / 'log', stop))

    def test_failed_steps_get_a_table_and_the_row_says_so(self):
        data = receipt(dict(kova=40, rust=50))
        step = dict(failed="['cargo', 'test'] exited 101 in /x; see /x/dev/task01.log", task=1,
                    step=dict(op='test', edit=7, kind='core'), log='dev/task01.log')
        data['cells'][1].update(dev=dict(failed='a command failed in 1 of 1 tasks', failures=[step]),
                                failures=[dict(step, phase='dev')], logs='failed/r0-1k-k1-rust-0')
        data['cells'][1]['release'] = data['cells'][1]['dev']
        self.assertIn("| Rust | 1k | 1 | 1 | dev | 1 | test, edit 7 (core) | ['cargo', 'test'] exited 101 in /x; "
                      'see /x/dev/task01.log | failed/r0-1k-k1-rust-0/dev/task01.log |', failures(data))
        dev, release = lifecycle(data, '1k')
        for table in dev, release, headline(data, '1k', 1):
            self.assertIn('| Rust (a command failed in 1 of 1 rounds) |', table)
        self.assertEqual(failures(receipt(dict(kova=40, rust=50))), '')

    def test_each_edit_is_followed_by_the_loops_step_alone_and_the_release_checks_the_last_edit(self):
        """The test loop runs the test command alone after each edit (no build, no binary to check); the build
        loop a build whose fresh binary is checked. Both end with a release build checked against the last edit's
        checksum."""
        states = swarm.States(1)
        _, first, edits = states.get('hello', 1, 0)
        for loop in 'test', 'build':
            with tempfile.TemporaryDirectory() as tmp:
                root, phases = Path(tmp) / 'cell', []
                root.mkdir()

                def scope(path, tasks, env, smoke, cpus):
                    phases.append(tasks)
                    if len(phases) > 1:
                        return dict(failed='stopped here', failures=[])
                    for ops in tasks:  # what the tasks leave in their worktrees, without running a command
                        shutil.copytree(root / 'repo', ops[0]['argv'][-1], ignore=shutil.ignore_patterns('.git'))
                        for op in ops:
                            if 'copy' in op:
                                swarm.operation(op, {}, None)
                    return dict(tasks=[], wall_ns=1, peak_bytes=1)

                args = SimpleNamespace(kova='kova', out=Path(tmp), smoke=True)
                with mock.patch.object(swarm, 'scope', scope), \
                        mock.patch.object(swarm, 'account', lambda *a, **k: (b'', {})):
                    swarm.cell(root, 'rust', 'hello', 1, 1, loop, os.environ.copy(), args, 1, states)
            [[dev], [[release]]] = phases
            steps = [op for op in dev if 'copy' not in op]
            self.assertEqual([op['op'] for op in steps], ['worktree', *[loop] * (1 + len(edits))])
            self.assertEqual([op['kind'] for op in steps[1:]], ['first', *(kind for kind, _, _ in edits)])
            if loop == 'test':
                self.assertFalse(any('exe' in op for op in steps))
            else:
                self.assertEqual([op['stdout'] for op in steps[1:]], [first, *(c for _, _, c in edits)])
                self.assertTrue(all(op['fresh'] for op in steps[1:]))
            self.assertEqual((release['op'], release['exe'], release['stdout']),
                             ('release', 'target/release/buildcompare', edits[-1][2]))

    def test_a_binary_that_prints_another_checksum_fails_its_step(self):
        with tempfile.TemporaryDirectory() as tmp:
            tmp = Path(tmp)
            (tmp / 'exe').write_text('#!/bin/sh\necho 41\n')
            (tmp / 'exe').chmod(0o755)
            op = dict(op='release', argv=['true'], cwd=tmp, exe='exe', args=[], stdout='41\n')
            self.assertEqual([r['op'] for r in task([op], {}, tmp / 'log')], ['release', 'check'])
            with self.assertRaisesRegex(ValueError, r"expected '42\\n', got b'41\\n'"):
                task([dict(op, stdout='42\n')], {}, tmp / 'log')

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
