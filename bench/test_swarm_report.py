"""The worktree-swarm report renders a receipt's memory columns, old receipts without sampled process memory
included, its retried worktree adds and its failed steps; the sampler keeps the peak of the parts' sum and of each
part; a worktree add is retried a bounded number of times; a failed step names itself and stops a task; what files
occupy on a compressing disk is read with compsize where it may run."""

import os
from pathlib import Path
import shutil
import sys
import tempfile
from threading import Event
from types import SimpleNamespace
import unittest
from unittest import mock

BENCH = Path(__file__).resolve().parent
sys.path.append(str(BENCH / 'build_compare'))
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


class NativeCommandsTest(unittest.TestCase):
    def test_zig_uses_debug_tests_and_releasefast_for_the_program(self):
        self.assertEqual(swarm.commands('zig'),
                         dict(build=['zig', 'build'], release=['zig', 'build', '-Doptimize=ReleaseFast'],
                              test=['zig', 'build', 'test', '--summary', 'all'], split=['zig', 'build', 'tests-build'],
                              exe='zig-out/bin/buildcompare', release_exe='zig-out/bin/buildcompare'))
        self.assertIn(swarm.MACHINE['zig'], swarm.WARMED)

    def test_cpp_configures_on_the_first_command_and_reuses_the_build_tree_after_edits(self):
        cmd = swarm.commands('cpp')
        for step, name in (('build', 'dev'), ('test', 'test'), ('split', 'tests-build')):
            self.assertEqual(cmd[step], ['cmake', '--build', '--preset', name])
            self.assertEqual(swarm.commands('cpp', first=True)[step], ['cmake', '--workflow', '--preset', name])
        self.assertEqual(cmd['release'], ['cmake', '--workflow', '--preset', 'release'])
        self.assertEqual((cmd['exe'], cmd['release_exe']), ('build/debug/buildcompare', 'build/release/buildcompare'))
        self.assertIsNone(swarm.MACHINE['cpp'])

    def test_counts_come_from_the_tool_summaries(self):
        for lane, output in (('zig', 'Build Summary: 3/3 steps succeeded; 13/13 tests passed\n'),
                             ('cpp', '100% tests passed, 0 tests failed out of 13\n')):
            with self.subTest(lane=lane):
                self.assertEqual(swarm.tests_run(lane, output, expected=13), (13, 13))
                with self.assertRaisesRegex(ValueError, 'expected 12'):
                    swarm.tests_run(lane, output, expected=12)
                with self.assertRaisesRegex(ValueError, 'no test summary'):
                    swarm.tests_run(lane, '', expected=13)
        self.assertEqual(swarm.tests_run('zig', 'Build Summary: 3/3 steps succeeded; 1/1 test passed\n', expected=1), (1, 1))
        self.assertEqual(swarm.tests_run('zig', 'test success\n+- run test cached\n', expected=13), (0, 13))

    def test_blood_runs_its_default_commands_from_a_home_of_the_cells_own(self):
        cmd = swarm.commands('blood')
        self.assertEqual((cmd['build'], cmd['test'], cmd['release']),
                         (['blood', 'build', '--dev'], ['blood', 'test'], ['blood', 'build', '--release']))
        self.assertIn(swarm.MACHINE['blood'], swarm.WARMED)
        env = swarm.blood_env(dict(PATH='/usr/bin', HOME='/user', BLOOD_DAEMON='1', TMPDIR='/t'), Path('/tools'),
                              Path('/cell/blood-home'))
        self.assertEqual(env, dict(PATH='/tools:/usr/bin', HOME='/cell/blood-home', TMPDIR='/t',
                                   XDG_CACHE_HOME='/cell/blood-home/.cache', XDG_STATE_HOME='/cell/blood-home/.local/state'))

    def test_blood_counts_the_tests_it_ran_and_those_it_replayed(self):
        line = 'ok listed=0 picked=13 executed={} passed={} failed={} skipped=0 refused=0{}\n'
        self.assertEqual(swarm.tests_run('blood', line.format(13, 13, 0, ''), expected=13), (13, 13))
        self.assertEqual(swarm.tests_run('blood', line.format(3, 13, 0, ' cached=10'), expected=13), (3, 13))
        for output, error in ((line.format(3, 13, 0, ' cached=10'), 'expected 12'),
                              (line.format(3, 12, 0, ' cached=9'), '12/13 tests passed'),
                              (line.format(13, 12, 1, ''), 'no test summary')):
            with self.subTest(output=output), self.assertRaisesRegex(ValueError, error):
                swarm.tests_run('blood', output, expected=12 if error == 'expected 12' else 13)

    def test_zig_counts_with_forced_terminal_colors(self):
        summary = '\x1b[36m\x1b[1mBuild Summary: \x1b[0m3/3 steps succeeded\x1b[2m\x1b[0m'
        self.assertEqual(swarm.tests_run('zig', summary + '; 13/13 tests passed\n', expected=13), (13, 13))
        self.assertEqual(swarm.tests_run('zig', summary + '\n\x1b(0mq\x1b(B run test\x1b[32m cached\x1b[0m\n',
                                        expected=13), (0, 13))


class SwarmReportTest(unittest.TestCase):
    def test_process_peak_beside_group_peak_with_ratio(self):
        data = receipt(dict(kova=40, rust=50))
        self.assertIn('| Rust | 2.000 · 1.000× | 1,800 · 1.000× | 1.000 · 1.000× | 300.000 · 3.000× | '
                      '50.000 · 1.250× |', headline(data, '1k', 1))
        dev, release = lifecycle(data, '1k')
        for table in dev, release:
            self.assertIn('| Group peak MiB | Group peak process memory MiB |', table)
            self.assertIn('| 300.000 · 3.000× | 50.000 · 1.250× |', table)  # one round: no spread

    def test_receipt_without_process_peak_renders_a_dash(self):
        data = receipt(dict(kova=None, rust=None))
        self.assertIn('| 300.000 · 3.000× | — |', headline(data, '1k', 1))
        for table in lifecycle(data, '1k'):
            self.assertIn('| 300.000 · 3.000× | — |', table)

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

                args = SimpleNamespace(kova='kova', out=Path(tmp), smoke=True, on_disk=True)
                with mock.patch.object(swarm, 'scope', scope), \
                        mock.patch.object(swarm, 'account', lambda *a, **k: (b'', {})), \
                        mock.patch.object(swarm, 'compsize', lambda paths: dict(disk=len(paths))):
                    result = swarm.cell(root, 'rust', 'hello', 1, 1, loop, os.environ.copy(), args, 1, states)
            [[dev], [[release]]] = phases
            self.assertGreater(result['disk']['dev_on_disk']['disk'], 0)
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


class OnDiskTest(unittest.TestCase):
    OUT = ('Processed 4 files, 17 regular extents (33 refs), 1 inline, 34 fragments.\n'
           'Type       Perc     Disk Usage   Uncompressed Referenced  \n'
           'TOTAL       15%     368643       2306051      4308995     \n'
           'none       100%     303107       303107       303107      \n'
           'zstd         3%     65536        2002944      4005888     \n')

    def run_compsize(self, returncode, stdout='', stderr=''):
        calls = []

        def run(argv, **kw):
            calls.append(argv)
            return SimpleNamespace(returncode=0 if argv[0] == 'sync' else returncode, stdout=stdout, stderr=stderr)

        with mock.patch.object(swarm.sp, 'run', run):
            return swarm.compsize([BENCH / 'build_compare', BENCH]), calls

    def test_compsize_reads_the_total_after_syncing_the_filesystem(self):
        got, calls = self.run_compsize(0, self.OUT)
        self.assertEqual(got, dict(disk=368643, uncompressed=2306051, referenced=4308995))
        a, b = str(BENCH / 'build_compare'), str(BENCH)
        self.assertEqual(calls, [['sync', '-f', a], ['sudo', '-n', 'compsize', '-b', a, b]])
        self.assertEqual(self.run_compsize(1, stderr='No files.\n')[0], dict(disk=0, uncompressed=0, referenced=0))
        with self.assertRaisesRegex(ValueError, 'a password is required'):
            self.run_compsize(1, stderr='sudo: a password is required\n')

    def test_a_directory_not_yet_written_reads_as_empty(self):
        # rust-shared's build directory doesn't exist at the cell's start: the reading is zero, not a failed sync.
        real = swarm.sp.run

        def run(argv, **kw):
            if argv[0] == 'sudo':
                return SimpleNamespace(returncode=1, stdout='', stderr='No files.\n')
            return real(argv, **kw)

        with tempfile.TemporaryDirectory() as tmp, mock.patch.object(swarm.sp, 'run', run):
            self.assertEqual(swarm.compsize([Path(tmp) / 'rust-build']), dict(disk=0, uncompressed=0, referenced=0))

    def test_the_run_reads_bytes_on_disk_only_on_btrfs_with_compsize_allowed(self):
        def probe(fs, returncode, stderr=''):
            with mock.patch.object(swarm.sp, 'run', lambda argv, **kw: SimpleNamespace(
                    returncode=returncode, stdout='', stderr=stderr)):
                return swarm.on_disk_here(Path('/out'), fs)

        self.assertTrue(probe('btrfs', 1, 'No files.\n'))  # compsize ran as root on the empty output directory
        self.assertFalse(probe('btrfs', 1, 'sudo: a password is required\n'))
        self.assertFalse(probe('btrfs', 1, 'sudo: compsize: command not found\n'))
        self.assertFalse(probe('ext2/ext3', 0))

    def test_compression_is_read_from_the_mount_options(self):
        for options, want in (('rw,relatime,compress=zstd:1,ssd', 'zstd:1'), ('rw,compress-force=lzo', 'lzo'),
                              ('rw,relatime', 'none')):
            with mock.patch.object(swarm, 'capture', lambda *argv: options):
                self.assertEqual(swarm.compression(Path('/out')), want)


if __name__ == '__main__':
    unittest.main()
