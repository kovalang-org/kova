"""Other targets: flags, rows, rounds, the load gate, the bar and the reports."""

import os
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest import mock

import results_summary
import targets


def sample(lane, cpu, rss=1024, round_=0, **extra):
    return dict(lane=lane, cpu_us=cpu, max_rss_kib=rss, round=round_, **extra)


def receipt(runtime, x86_runtime):
    return dict(date='2026-01-01T00:00:00+00:00', git='0' * 40, reps=1, load_start=[1, 1, 1], load_end=[1, 1, 1],
                runtime=runtime, build={},
                host=dict(target='linux-aarch64', cpu='cpu', cpus=1, memory_gib=1, os='os', kernel='k', page_size=4096),
                x86=dict(source=dict(receipt='r', date='2026-01-01', git='1' * 40, host='x86'), runtime=x86_runtime,
                         build={}))


class TargetsTest(unittest.TestCase):
    def test_c_flags_drop_only_the_x86_baseline(self):
        for name in ('nbody', 'startup_hello'):
            self.assertEqual(set(targets.inputs.c_flags(name)) - set(targets.c_flags(name)), {'-march=x86-64'})
        self.assertNotIn('-lm', targets.c_flags('startup_hello'))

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

    def test_rows(self):
        # The timed tier has every input with a port, regex logs and the long rows included; the smoke tier the
        # default x86-64 set's.
        self.assertIn('regex_logs-main', targets.ROWS)
        self.assertTrue({'lox/fib/full', 'loc/200000', 'loc/zig-lib', 'regex_logs-main'} <= set(targets.FULL_ROWS))
        self.assertFalse({'set-main', 'text_walks/words', 'lox/fib/full', 'loc/200000'} & set(targets.ROWS))
        self.assertFalse([k for k in targets.FULL_ROWS if k == 'set-main' or k.startswith('text_walks/')])
        self.assertTrue({'byte_hash/order', 'byte_hash/shifts'} <= set(targets.ROWS))
        self.assertEqual(targets.BUILDS.count('byte_hash'), 1)
        self.assertTrue({'shortest_paths/hand', 'shortest_paths/std'} <= set(targets.ROWS))
        self.assertEqual(targets.BUILDS.count('shortest_paths'), 1)
        self.assertTrue({'alignment/trace', 'alignment/score'} <= set(targets.ROWS))
        self.assertEqual(targets.BUILDS.count('alignment'), 1)
        self.assertEqual(set(targets.row_action('shortest_paths/std', None)['excluded']), {'c'})
        self.assertIn('frontend', targets.ROWS)
        self.assertEqual(targets.BUILDS.count('frontend'), 1)
        self.assertTrue({'ownership_churn/nested', 'ownership_churn/records'} <= set(targets.ROWS))
        self.assertEqual(targets.BUILDS.count('ownership_churn'), 1)
        self.assertTrue({f'concurrency/{k}' for k in ('pingpong', 'spawn', 'mapreduce', 'lock')} <= set(targets.ROWS))
        self.assertEqual(targets.BUILDS.count('concurrency'), 1)
        self.assertTrue({'wide_ints/pidigits', 'wide_ints/mulhash'} <= set(targets.ROWS))
        self.assertEqual(targets.BUILDS.count('wide_ints'), 1)
        self.assertTrue({'unicode_text/fold', 'unicode_text/graphemes', 'unicode_text/width'} <= set(targets.ROWS))
        self.assertEqual(targets.BUILDS.count('unicode_text'), 1)
        self.assertTrue({'math_fns/blackscholes', 'math_fns/softmax', 'math_fns/trig'} <= set(targets.ROWS))
        self.assertEqual(targets.BUILDS.count('math_fns'), 1)
        self.assertTrue({'startup/hello', 'startup/cli'} <= set(targets.ROWS))
        self.assertTrue({'startup_hello', 'startup_cli'} <= set(targets.BUILDS))
        self.assertEqual(len(targets.FULL_ROWS), 75)

    def test_row_warms_each_lane_then_rotates_and_repeats_over_spread(self):
        calls, cpu = [], iter([100, 100, 100, 100, 110, 100, 100, 100, 100, 100, 100, 100])

        def run(argv, cwd, env):
            calls.append(argv[0])
            timed = not (len(calls) in (1, 2, 9, 10))  # a series starts with one untimed run per lane
            return dict(status=0, stdout=b'', stderr='', cpu_us=next(cpu) if timed else 1, max_rss_kib=1)

        lanes = {'release': mock.Mock(parent='.', __str__=lambda _: 'k'), 'c': mock.Mock(parent='.', __str__=lambda _: 'c')}
        with mock.patch.object(targets, 'run', side_effect=run), mock.patch.object(targets.inputs, 'oracle', return_value=1), \
                mock.patch.object(targets.inputs, 'warm_fixture'):
            result = targets.measure_row(dict(argv=[], kind='checksum'), lanes, 3, True)
        self.assertEqual(calls[:8], ['k', 'c', 'k', 'c', 'c', 'k', 'k', 'c'])
        self.assertEqual(len(result['spread']), 2)  # the first series spread 10% in Kova: timed again
        self.assertEqual(len(result['samples']), 12)
        self.assertEqual({len(ss) for ss in results_summary.target_samples(result).values()}, {3})
        self.assertEqual(results_summary.target_samples(result)['release'][0]['series'], 1)

    def test_gate_waits_for_the_load_then_refuses(self):
        loads = iter([[3.0], [2.5], [1.5]])
        with mock.patch.object(targets.time, 'sleep'):
            self.assertEqual(targets.gate(2, lambda: next(loads), 'here')['load'], [1.5])
            with mock.patch.object(targets, 'GATE_WAIT', 0), self.assertRaisesRegex(targets.NotTimed, 'above 2'):
                targets.gate(2, lambda: [2.1], 'here')

    def test_results_section_marks_loaded_rows_and_the_mac_load(self):
        r = receipt({'sort-main': dict(samples=[sample(lane, cpu, round_=i, series=0, load=[load], time=1000 + i)
                                                for i, (k, c, load) in enumerate([(100, 50, 1), (102, 50, 1),
                                                                                    (104, 50, 3.5)])
                                                for lane, cpu in (('release', k), ('c', c))], errors={}, reps=3),
                     'nbody-main': dict(samples=[sample(lane, 100, round_=i, series=0, load=[1], time=2000 + i)
                                                 for i in range(3) for lane in ('release', 'go')], errors={}, reps=3)},
                    {})
        r.update(tier='full', max_load=2, gate=dict(load=[1.5], waited_s=0), reps=3,
                 mac_load=dict(series=[[1990, 3.1], [2030, 2.0]]))
        x86 = {'sort-main': dict(release=dict(cpu_us=110), c=dict(cpu_us=100))}
        text = results_summary.target_section('linux-arm64', r, x86, '0' * 40)
        self.assertIn(f'**Commit:** `{"0" * 40}` · **Host:**', text)
        self.assertIn('(not the x86-64 receipt\'s)', results_summary.target_section('linux-arm64', r, x86, '1' * 40))
        self.assertIn('| `sort-main` ‡ | 0.10 ms | 2.040× (2.00–2.08) | 1.100× | — | — | — | — |', text)
        self.assertIn('| `nbody-main` ‡ | 0.10 ms | — | — | 1.000× (1.00–1.00) | — | — | — |', text)  # the Mac's 3.1
        self.assertIn('on the Mac hosting the virtual machine 3.1', text)
        self.assertIn('## Runtime CPU time on Linux (arm64)', text)

    def test_remote_runs_one_commit_on_every_host(self):
        # HEAD is resolved once, so a commit landing between the two hosts' runs changes neither.
        args = targets.argparse.Namespace(
            output='out', at='HEAD', host=['macos', 'linux-arm64'], full=False, only=None, reps=None,
            runtime_only=False, build_only=False, max_load=2, x86=None, x86_dev=None)
        with mock.patch.dict(targets.os.environ, KOVA_REMOTE_HOST='mac'), \
                mock.patch.object(targets, 'x86_reference'), mock.patch.object(targets, 'mac_load'), \
                mock.patch.object(targets, 'git', side_effect=['a' * 40, 'b' * 40]), \
                mock.patch.object(targets.sp, 'run', return_value=mock.Mock(returncode=75)) as run, \
                mock.patch.object(targets, 'say'):
            self.assertEqual(targets.remote(args), 1)
        self.assertEqual([c.args[0][c.args[0].index('--at') + 1] for c in run.call_args_list], ['a' * 40] * 2)
        self.assertEqual({c.kwargs['cwd'] for c in run.call_args_list}, {targets.ROOT})

    def test_quiet_hook_logs_and_a_failed_start_is_loud(self):
        with TemporaryDirectory() as d, mock.patch.object(targets, 'say') as said:
            hook = Path(d) / 'bench-quiet'
            hook.write_text('#!/bin/sh\necho "$1 done"\n[ "$1" = stop ]\n')
            hook.chmod(0o755)
            self.assertEqual(targets.quiet_hook('stop', [str(hook), 'stop'], 'here'), 0)
            self.assertEqual(targets.quiet_hook('start', [str(hook), 'start'], 'here'), 1)
        lines = [c.args[0] for c in said.call_args_list]
        self.assertIn('bench-quiet stop on here: exit 0\n  stop done', lines)
        self.assertIn('bench-quiet start FAILED on here (exit 1): what `stop` paused may still be stopped', lines)

    def test_measure_restarts_after_a_refused_gate(self):
        # The host's hook stops before the load gate and starts again however timing ends: here, refused.
        with TemporaryDirectory() as d:
            hook = Path(d) / targets.QUIET_HOOK
            hook.parent.mkdir(parents=True)
            hook.write_text(f'#!/bin/sh\necho "$1" >> {d}/calls\n')
            hook.chmod(0o755)
            args = targets.argparse.Namespace(full=True, only=['none'], build_only=False, runtime_only=False,
                                              reps=None, kova=sys.executable, max_load=2)
            with mock.patch.dict(os.environ, HOME=d), mock.patch.object(targets.signal, 'signal'), \
                    mock.patch.object(targets, 'build_launcher'), mock.patch.object(targets, 'host_info'), \
                    mock.patch.object(targets, 'say'), \
                    mock.patch.object(targets, 'gate', side_effect=targets.NotTimed('busy')):
                self.assertRaises(targets.NotTimed, targets.measure, args)
            self.assertEqual((Path(d) / 'calls').read_text(), 'stop\nstart\n')

    def test_remote_runs_the_macs_hook_around_the_vm_run(self):
        args = targets.argparse.Namespace(full=True, at='a' * 40, reps=None, only=None, runtime_only=False,
                                          build_only=False, max_load=2)
        for gate, code, error in [(None, 1, 'no receipt'), (targets.NotTimed('busy'), 0, 'busy')]:
            with self.subTest(error=error), mock.patch.object(targets, 'ssh', return_value='yes'), \
                    mock.patch.object(targets, 'quiet_hook', return_value=0) as hook, \
                    mock.patch.object(targets, 'gate', side_effect=gate), mock.patch.object(targets, 'mac_load'), \
                    mock.patch.object(targets, 'MacLoad'), \
                    mock.patch.object(targets.sp, 'run', return_value=mock.Mock(returncode=code)):
                with self.assertRaisesRegex(Exception, error):
                    targets.remote_one(args, 'linux-arm64', 'mac', Path('out'), {}, 0)
                self.assertEqual([c.args[0] for c in hook.call_args_list], ['stop', 'start'])
                self.assertEqual(hook.call_args.args[1][-1],
                                 'exec "${SHELL:-/bin/sh}" -l -c \'exec "$HOME/.config/kova/bench-quiet" start\'')

    def test_variable_work_row_reads_per_operation(self):
        self.assertEqual(targets.cpu('lox/zoo_batch/smoke', dict(cpu_us=0.27)), '0.2700 µs/op')
        self.assertEqual(targets.cpu('nbody-main', dict(cpu_us=264000)), '264.0 ms')


if __name__ == '__main__':
    unittest.main()
