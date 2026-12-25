"""Row counts: the bar's verdict, the figures per layout, and the commands each phase runs."""

from contextlib import redirect_stdout
from io import StringIO
import json
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest import mock

import row_counts as rc


def layout(base_cycles, head_cycles, base_instr=1000, head_instr=1000, **extra):
    return ([dict(lane='base', instructions=base_instr, cycles=c, **extra) for c in base_cycles] +
            [dict(lane='head', instructions=head_instr, cycles=c, **extra) for c in head_cycles])


class VerdictTest(unittest.TestCase):
    def test_instructions_regress_at_half_a_percent(self):
        self.assertEqual(rc.verdict(.005, [0, 0, 0, 0], 4), 'regressed')
        self.assertEqual(rc.verdict(.0049, [0, 0, 0, 0], 4), 'ok')

    def test_cycles_regress_only_when_every_one_of_four_layouts_reaches_two_percent(self):
        self.assertEqual(rc.verdict(0, [.02, .03, .021, .05], 4), 'regressed')
        self.assertEqual(rc.verdict(0, [.02, .03, .019, .05], 4), 'too close')
        self.assertEqual(rc.verdict(0, [.02, .03, -.01, .01], 4), 'too close')
        self.assertEqual(rc.verdict(0, [.036, -.026, -.01, 0], 4), 'ok')
        self.assertEqual(rc.verdict(0, [.019, -.01, .01, 0], 4), 'ok')

    def test_fewer_distinct_layouts_are_too_close(self):
        self.assertEqual(rc.verdict(0, [.03, .03, .03], 3), 'too close')
        self.assertEqual(rc.verdict(0, [.03] * 4, 1), 'too close')


class SummaryTest(unittest.TestCase):
    def test_min_and_median_per_layout_and_the_spread_across_layouts(self):
        s = rc.summarize([layout([100, 110, 120], [102, 104, 130], head_instr=1010),
                          layout([200, 200, 210], [196, 230, 240], head_instr=1010)], 2)
        self.assertAlmostEqual(s['instructions_delta'], .01)
        self.assertAlmostEqual(s['layouts'][0]['min'], .02)
        self.assertAlmostEqual(s['layouts'][0]['median'], 104 / 110 - 1)
        self.assertAlmostEqual(s['layouts'][1]['min'], -.02)
        self.assertAlmostEqual(s['spread']['base'], 1.0)
        self.assertEqual(s['verdict'], 'regressed')  # +1% instructions

    def test_a_layout_is_over_the_bar_only_by_both_min_and_median(self):
        # Identical programs whose runs fall into two modes: the base caught the fast one.
        bimodal = layout([8700, 9100, 9150], [9080, 9100, 9160])
        s = rc.summarize([bimodal] * 4, 4)
        self.assertGreater(s['layouts'][0]['min'], .02)
        self.assertEqual(s['verdict'], 'ok')
        # The other way round: the median over the bar, the min under it.
        slow_median = layout([100, 100, 101], [101, 105, 106])
        self.assertGreater(rc.summarize([slow_median] * 4, 4)['layouts'][0]['median'], .02)
        self.assertEqual(rc.summarize([slow_median] * 4, 4)['verdict'], 'ok')
        self.assertEqual(rc.summarize([layout([100, 101, 102], [103, 104, 105])] * 4, 4)['verdict'], 'regressed')

    def test_variable_work_is_per_operation(self):
        samples = layout([100], [100], extra=None)
        samples = [dict(s, work=1 if s['lane'] == 'base' else 2, variable_work=True) for s in samples]
        s = rc.summarize([samples] * 4, 4)
        self.assertAlmostEqual(s['instructions_delta'], -.5)
        self.assertAlmostEqual(s['layouts'][0]['min'], -.5)
        self.assertEqual(s['verdict'], 'ok')

    def test_report_names_identical_layouts_and_failures(self):
        rows = {'sieve-main': dict(rc.summarize([layout([100], [100])] * 2, 1), same_bytes=True),
                'map-main': dict(error='layout 1: measure exit 124: timeout')}
        text = rc.render(dict(base='a', head='b', target='linux-x86_64', layouts=2, rounds=1, uptime=['up'],
                              load=dict(min=1, max=2), rows=rows))
        self.assertIn('ok (layouts identical, same bytes)', text)
        self.assertIn('failed: layout 1: measure exit 124', text)
        self.assertIn('1.0–2.0', text)


class PlumbingTest(unittest.TestCase):
    def test_arguments(self):
        args = rc.parser().parse_args(['--base', 'main', '--head', 'HEAD', '--rows', 'lox', 'sieve'])
        self.assertEqual((args.layouts, args.rounds, args.mac, args.selfhost), (4, 5, False, None))
        with self.assertRaises(SystemExit), mock.patch('sys.stderr'):
            rc.parser().parse_args(['--base', 'a', '--head', 'b', '--rows', 'x', '--layouts', '0'])

    def test_rows_are_baseline_pairs_selection_plus_the_selfhost_row(self):
        rows, selfhost = rc.selection(['lox', 'loc', 'sieve', 'selfhost'], False)
        self.assertIn('lox/fib/smoke', rows)
        self.assertIn('lox/fib/full', rows)
        self.assertIn('loc/5000', rows)
        self.assertNotIn('loc/200000', rows)
        self.assertIn('sieve-main', rows)
        self.assertTrue(selfhost)
        with self.assertRaises(ValueError):
            rc.selection(['nonesuch'], False)
        with self.assertRaisesRegex(ValueError, 'selfhost'):
            rc.selection(['sieve', 'selfhost'], True)
        with self.assertRaisesRegex(ValueError, 'build_scale/10k'):
            rc.selection(['build_scale/10k'], True)

    def test_a_compiler_is_a_file_or_a_commits_install(self):
        with TemporaryDirectory() as folder:
            kova = Path(folder, 'kova')
            kova.write_text('')
            self.assertEqual(rc.compiler(str(kova))['kova'], str(kova.resolve()))
            with mock.patch('kova_at.resolve', return_value='ab' * 20) as resolve, \
                 mock.patch('kova_at.install', return_value=Path(folder)) as install:
                found = rc.compiler('main')
        resolve.assert_called_once_with('main')
        install.assert_called_once_with('ab' * 20)
        self.assertEqual(found, dict(kova=str(Path(folder, 'bin/kova')), name='main (ababababa)'))

    def test_a_commits_first_compiler_is_not_measured(self):
        with TemporaryDirectory() as folder:
            kova = Path(folder, 'bin/kova')
            kova.parent.mkdir()
            kova.write_text('')
            Path(folder, 'REVISION').write_text(f'{"ab" * 20}\nrelease\nseed {"5e" * 32}\n')
            self.assertEqual(rc.compiler(str(kova))['kova'], str(kova.resolve()))
            Path(folder, 'REVISION').write_text(f'{"ab" * 20}\nfirst\nseed {"5e" * 32}\n')
            with self.assertRaisesRegex(SystemExit, 'kova_at.py --release-exact ababababa'):
                rc.compiler(str(kova))

    def test_the_mac_needs_installs_that_link_for_it(self):
        with TemporaryDirectory() as folder:
            kova = Path(folder, 'bin/kova')
            (kova.parent / 'kova-runtime').mkdir(parents=True)
            kova.write_text('')
            args = mock.Mock(rows=['sort'], mac=True, selfhost=None, base=str(kova), head=str(kova))
            with self.assertRaisesRegex(SystemExit, 'does not link for macOS'):
                rc.run(args)

    def test_layout_zero_builds_as_shipped_and_others_with_the_seed(self):
        calls = []

        def compile_copy(work, kova, source, *, env, release, extra, package):
            calls.append((env.get(rc.SEED_ENV), release, extra, package))
            return [Path(work, 'exe')]

        with mock.patch.object(rc.paired_runs, 'compile_copy', side_effect=compile_copy), \
             mock.patch.dict('os.environ', {rc.SEED_ENV: '9'}):
            rc.build_one(Path('w'), 'kova', Path('src'), '.', 0, None)
            rc.build_one(Path('w'), 'kova', Path('src'), 'tools/kova-bench', 3, 'macos-arm64')
        self.assertEqual(calls, [(None, True, (), '.'), ('3', True, ('--target=macos-arm64',), 'tools/kova-bench')])

    def test_each_row_and_round_is_one_measure_chunk(self):
        with TemporaryDirectory() as folder:
            out = Path(folder)

            def run(argv, **kwargs):
                self.assertEqual(argv[:3], [rc.HEAVY, 'measure', '--'])
                self.assertEqual(argv[-4:-2], ['_chunk', str(out)])
                row, round_ = argv[-2], int(argv[-1])
                if row == 'bad' and round_ == 1:
                    return rc.sp.CompletedProcess(argv, 124, '', 'line\nheavy.sh: timed out\n')
                samples = [dict(lane=lane, layout=k, round=round_, cycles=1) for k in range(2) for lane in rc.LANES]
                (out / 'counts' / f'{rc.safe(row)}-r{round_}.json').write_text(json.dumps(dict(samples=samples,
                                                                                             load=[1, 2])))
                return rc.sp.CompletedProcess(argv, 0, '', '')

            with mock.patch.object(rc.sp, 'run', side_effect=run) as ran, mock.patch.object(rc, 'say'):
                found = rc.time_here(out, dict(layouts=2, rounds=3), dict(rows={'lox/fib/smoke': {}, 'bad': {}}))
        self.assertEqual(ran.call_count, 5)
        self.assertEqual([[(s['lane'], s['round']) for s in layout['samples']] for layout in found['lox/fib/smoke']],
                         [[('base', 0), ('head', 0), ('base', 1), ('head', 1), ('base', 2), ('head', 2)]] * 2)
        self.assertEqual(found['lox/fib/smoke'][0]['load'], [1, 2] * 3)
        self.assertEqual(found['bad'], dict(error='round 1: measure exit 124: heavy.sh: timed out'))

    def test_a_chunk_runs_every_layout_pinned_under_perf_alternating_and_checks_every_output(self):
        with TemporaryDirectory() as folder:
            out = Path(folder)
            exes = {lane: [str(out / lane / f's{i}' / 'exe') for i in range(2)] for lane in rc.LANES}
            item = dict(action={'kind': 'scale', 'argv': []}, seed={}, exes=exes)
            (out / 'plan.json').write_text(json.dumps(dict(rows={'build_scale/10k': item}, launcher='launcher')))
            (out / 'counts').mkdir()
            order = []

            def run(argv, cwd, env, stdin, **kwargs):
                self.assertEqual(argv[:4], ['setarch', '-R', 'perf', 'stat'])
                self.assertIn('{instructions:u,cycles:u}', argv)
                self.assertEqual(argv[argv.index('--') + 1:][:2], ['launcher', 'none'])
                exe = Path(argv[-1])
                self.assertEqual(cwd, exe.parent)
                order.append((exe.parent.parent.name, exe.parent.name))
                n = 1000 if order[-1][0] == 'base' else 1001
                stat = Path(argv[argv.index('-o') + 1])
                stat.write_text(f'{n};;instructions:u;1;100.00;;\n2000;;cycles:u;1;100.00;;\n')
                return rc.sp.CompletedProcess(argv, 0, b'42\n', b'')

            with mock.patch.object(rc.sp, 'run', side_effect=run):
                rc.chunk(out, 'build_scale/10k', 1)
            found = json.loads((out / 'counts/build_scale-10k-r1.json').read_text())
        self.assertEqual(order, [('head', 's0'), ('base', 's0'), ('base', 's1'), ('head', 's1')])
        self.assertEqual([(s['lane'], s['layout'], s['instructions'], s['cycles']) for s in found['samples']],
                         [('head', 0, 1001, 2000), ('base', 0, 1000, 2000), ('base', 1, 1000, 2000),
                          ('head', 1, 1001, 2000)])
        self.assertEqual(len(found['load']), 2)

    def test_mac_counts_use_the_stderr_summary_for_discarded_payloads(self):
        row = 'output_volume/fasta'
        with TemporaryDirectory() as folder:
            out = Path(folder)
            exe = out / 'program'
            exe.write_text('#!/bin/sh\nprintf "payload\\n"\nprintf "255852544 16347611707032679532 123\\n" >&2\n')
            exe.chmod(0o755)
            rc.save(out / 'plan.json', dict(layouts=1, rounds=1, rows={row: {lane: [exe.name] for lane in rc.LANES}}))

            def run(argv, cwd, env):
                proc = rc.sp.run(argv, cwd=cwd, env=env, capture_output=True)
                return dict(status=proc.returncode, stdout=proc.stdout, stderr=proc.stderr, instructions=1, cycles=1)

            report = StringIO()
            with mock.patch('targets.build_launcher'), mock.patch('targets.run', side_effect=run), \
                 redirect_stdout(report), mock.patch.object(rc, 'say'):
                rc.mac_measure(out)
        result = json.loads(report.getvalue())['rows'][row]
        self.assertIsInstance(result, list, result)
        samples = result[0]['samples']
        self.assertEqual([s['work'] for s in samples], [255_852_544] * 2)


if __name__ == '__main__':
    unittest.main()
