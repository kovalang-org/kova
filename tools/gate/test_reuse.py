"""Tests for a whole `full` run taking the lanes `main` passed on the same commit."""

from contextlib import redirect_stdout
import io
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import Mock, patch

from batch import PLAN_VERSION, STAGES, Gate, Step, batch, configure, development_roles, plan, reuse, routing
import seed_build
from test_test_cli import Diff, FastCheckout
from test_verdicts import sequential

t = routing()
SHA = 'c' * 40
PATHS = ('src/opt/a.kova',)  # main also runs native-probes, value-fuzz and source-fuzz


def setUpModule():
    # A plan with a route to the Mac, wherever the tests run: without one, x86-64 Linux leaves out the target lanes.
    unittest.enterModuleContext(patch.dict('os.environ', KOVA_REMOTE_HOST='mac'))


def config(tier, base='b' * 40, paths=PATHS):
    return configure(tier, None, Diff(paths, base=base), Path('/missing.jsonl'))


def main_run(main, base='b' * 40, paths=PATHS, options=None, **verdicts):
    """A whole main run's plan and REPORT.md in `main`: each planned lane passes unless `verdicts`
    (lane with underscores: verdict, None for no row) says otherwise."""
    cfg = config('main', base, paths) | (options or {})
    main.mkdir(parents=True)
    (main / 'plan.json').write_text(json.dumps({'version': PLAN_VERSION, 'candidate': SHA, 'options': cfg}))
    g = Gate(main, cfg, SHA)
    g.compilers['core'] = ['compiler: candidate kova sha256=abc version=kova']
    for lane, (run, why) in plan(cfg).items():
        verdict = verdicts.get(lane.replace('-', '_'), 'pass' if run else 'skip')
        if verdict == 'skip':
            g.skip(lane, why)
        elif verdict:
            g.receipts[lane] = [Step(lane, 'run', 0, 1.0, 2.0, [])]
            g.verdicts[lane] = (verdict, [])
    g.report(elapsed=1)


class Reuse(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp')))
        self.out = self.enterContext(redirect_stdout(io.StringIO()))
        self.main = self.root / 'main' / SHA

    def reused(self):
        return set((reuse(config('full'), self.main) or {'lanes': {}})['lanes'])

    def test_an_equal_plan_that_passed_in_main_is_reused(self):
        main_run(self.main)
        taken = reuse(config('full'), self.main)
        # The arm64 lanes and difftest run fresh seeds; the case lanes also verify each lowered body.
        self.assertEqual(set(taken['lanes']), {'kova-check', 'check-docs', 'core', 'c-table-parity'})
        self.assertEqual(set(taken['lanes'].values()), {2.0})
        self.assertEqual((taken['directory'], taken['receipts']), (str(self.main), str(
            next(self.main.glob('runs/run-*')).relative_to(self.main))))

    def test_another_compiler_or_builder_supplies_nothing(self):
        main_run(self.main)
        self.assertTrue(reuse(config('full'), self.main))
        for other in (dict(compiler='development'), dict(builder={'manifest': 'other'})):
            with self.subTest(other):
                self.assertIsNone(reuse(dict(config('full'), **other), self.main))

    def test_a_different_selection_runs(self):
        # python-tests: full runs every suite; checking-heap: changed cases since another green commit.
        main_run(self.main, base='a' * 40)
        reused = self.reused()
        self.assertNotIn('python-tests', reused)
        self.assertNotIn('checking-heap', reused)
        self.assertIn('core', reused)
        for lane in ('native-probes', 'value-fuzz', 'source-fuzz'):
            self.assertNotIn(lane, reused)

    def test_a_main_that_a_runtime_change_routed_lends_its_conformance_run(self):
        main_run(self.main)
        self.assertNotIn('runtime-conformance', self.reused())
        main_run(self.root / 'runtime' / SHA, paths=(*PATHS, 'lib/runtime/io.c'))
        self.assertIn('runtime-conformance', reuse(config('full'), self.root / 'runtime' / SHA)['lanes'])

    def test_a_failed_skipped_or_missing_lane_runs(self):
        main_run(self.main, core='FAIL', difftest=None, check_docs='incomplete', c_table_parity='skip')
        reused = self.reused()
        for lane in ('core', 'difftest', 'check-docs', 'c-table-parity'):
            self.assertNotIn(lane, reused)
        self.assertIn('kova-check', reused)

    def test_without_a_whole_main_receipt_everything_runs(self):
        self.assertIsNone(reuse(config('full'), self.main))
        main_run(self.main)
        judged = (self.main / 'verdicts.json').read_text()
        (self.main / 'verdicts.json').unlink()
        self.assertIsNone(reuse(config('full'), self.main))
        (self.main / 'verdicts.json').write_text(judged)
        saved = json.loads((self.main / 'plan.json').read_text())
        (self.main / 'plan.json').write_text(json.dumps(dict(saved, version=PLAN_VERSION - 1)))
        self.assertIsNone(reuse(config('full'), self.main))

    def test_verdicts_judged_by_another_driver_are_not_taken(self):
        # Both plans are rowed by this driver; main's commands and checks came from the one that ran it.
        main_run(self.main)
        self.assertTrue(self.reused())
        with patch('batch.DRIVER', 'another'):
            self.assertIsNone(reuse(config('full'), self.main))

    def test_a_lane_that_runs_takes_what_it_needs_with_it(self):
        main_run(self.main, kova_check='FAIL', cases_diagnostics='FAIL')
        reused = self.reused()
        # The ordinary pass writes one file and checks the inventory.
        for lane in ('kova-check', 'cases', 'cases-diagnostics', 'case-classes', 'case-containment'):
            self.assertNotIn(lane, reused)
        self.assertEqual(reused, {'check-docs', 'core', 'c-table-parity'})

    @patch('batch.verify_lowered', return_value=True)  # equal case checks in both tiers lend the case rows too
    def test_batch_takes_main_verdicts_receipts_and_kept_outputs(self, _):
        main_run(self.main)
        kept = self.main / 'core/kept.json'
        kept.parent.mkdir()
        kept.write_text('{}')
        (self.main / 'ordinary-cases.jsonl').write_text('{"case": "hello", "class": "eligible"}\n')
        cfg = dict(config('full'), reuse=reuse(config('full'), self.main))
        (self.root / 'full' / SHA).mkdir(parents=True)
        g = Gate(self.root / 'full' / SHA, cfg, SHA)
        hello = self.root / 'hello'
        hello.mkdir()
        (hello / 'expected.txt').write_text('pass  main.test.kova "test"\n')
        ran, dispatched = [], {}

        def check(lane, *args, **kwargs):
            ran.append(lane)
            return True

        def cases(gate, lanes, jobs):
            ran.extend(lane.name for lane in lanes)
            return Mock(run=lambda pool: {lane.name: {} for lane in lanes})

        def dispatch(*args):
            dispatched.update(args[1])
            sequential(*args)

        with (patch('batch.git', side_effect=lambda *a: 'tests/cases/programs/hello/expected.txt\0' if a[0] == 'ls-files' else ''),
              patch('batch.case_paths', return_value={'hello': hello}),
              patch('batch.dispatch', side_effect=dispatch),
              patch('batch.case_classes', return_value={'hello': {'class': 'eligible'}}),
              patch('batch.python_tests', side_effect=lambda gate: ran.append('python-tests') or True),
              patch('batch.CaseLanes', side_effect=cases),
              patch('batch.kova_check'), patch('batch.pack_cases'), patch('batch.build_pairs'),
              patch('batch.target_lane'),
              patch.object(g, 'run', return_value=Mock(errors=lambda **_: [])),
              patch('batch.soundness_checks'), patch('batch.route_checks') as route,
              patch.object(g, 'check', side_effect=check)):
            batch(g)
        self.assertFalse(set(cfg['reuse']['lanes']) & {*ran, *route.call_args.args[3]})
        # Stage 0 runs what is left of it beside the builds.
        self.assertEqual(set(dispatched) & set(STAGES[0][1]), {'python-tests'})
        self.assertFalse(set(cfg['reuse']['lanes']) & set(dispatched))
        self.assertIn('sanitized-runtime', ran)
        receipts = next(self.main.glob('runs/run-*')).relative_to(self.main)
        self.assertEqual(g.verdicts['core'], ('pass', [
            f'reused from main {SHA}: [receipts](../../main/{SHA}/{receipts}/core/)']))
        # What a lane keeps and the ordinary rows are the next full's baselines: linked, not copied.
        self.assertEqual(os.stat(g.directory / 'core/kept.json').st_ino, kept.stat().st_ino)
        self.assertEqual((g.directory / 'ordinary-cases.jsonl').read_text(), (self.main / 'ordinary-cases.jsonl').read_text())
        g.report(elapsed=1)
        report = (g.directory / 'REPORT.md').read_text()
        self.assertIn('compiler: candidate kova sha256=abc version=kova', report)
        self.assertIn('| core | pass (candidate) (reused from main) | — | — | — | — | — |', report)
        self.assertIn('| eligible | 1 |', report)
        self.assertIn(f'{len(cfg["reuse"]["lanes"])} reused from main', g.summary(elapsed=1)[0])


class DryRun(unittest.TestCase):
    def test_full_lists_the_lanes_it_reuses_and_main_or_a_lane_never_does(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            root = Path(tmp)
            builder = {'manifest': 'pin', 'darwin': os.environ.get('DARWIN_MANIFEST')}
            main_run(root / 'main' / SHA, options=dict(development_roles(None), builder=builder))
            with (patch.dict('os.environ', GITHUB_RUN_ID='7'), patch.object(seed_build, 'main_builder', return_value=builder),
                  patch.object(t, 'receipt_root', return_value=root), patch.object(t, 'commit', return_value=SHA),
                  patch.object(t, 'ancestor', return_value=True), patch.object(t, 'green_base', return_value='b' * 40),
                  patch.object(t, 'changes', side_effect=lambda base, **_: Diff(PATHS, base=base))):
                outputs = {}
                for argv in (['full'], ['main'], ['full', '--only', 'core']):
                    if argv == ['main']:
                        # The reference plan above is not a resumable development run.
                        (root / 'main' / SHA).rename(root / 'reference')
                    with redirect_stdout(io.StringIO()) as out:
                        self.assertEqual(t.main([*argv, '--dry-run']), 0)
                    outputs[' '.join(argv)] = out.getvalue().splitlines()
        lines = outputs['full']
        self.assertIn('  reuse core                reused from main cccccccccccc (2 CPU-s)', lines)
        # full's lowered verification makes these other checks than main's.
        self.assertIn('  run   difftest            seeds 0..127 against the recorded results, then five minutes of memory programs from '
                      'seed 7000000; lowered verification', lines)
        for lane in ('cases', 'cases-diagnostics'):
            self.assertTrue(any(line.startswith(f'  run   {lane} ') for line in lines))
        self.assertEqual(lines[-1], '  reused: 5 lanes passed in main cccccccccccc, 10 CPU-s of its run')
        for argv in ('main', 'full --only core'):
            self.assertFalse([line for line in outputs[argv] if 'reuse' in line], argv)


class FastReuse(FastCheckout):
    def test_saved_cost_is_not_charged_to_the_new_invocation(self):
        self.write('tools/helper.py')
        with patch.object(t, 'usage', side_effect=[(10, 1), (22, 55), (22, 55), (22.1, 55)]):
            self.assertIn('cpu 12.0s, peak RSS 55 MiB', self.fast())
            self.assertIn('py-tools', self.commands)
            self.commands.clear()
            saved = self.fast('-v')
        self.assertFalse(self.commands)
        self.assertIn('cpu 0.1s', saved)
        self.assertIn('saved (same tree, base and selection)', saved)
        self.assertIn('py-tools: tools (tools/helper.py)', saved)

    def test_parallel_queue_intervals_are_counted_once(self):
        log = self.write('queue.log', '5 1\n7 -1\n1 1\n6 -1\n2 1\n3 -1\n10 1\n11 -1\n')
        self.assertEqual(t.queue_seconds(log), 7)
        log.write_text('1 1\n3 1\n4 -1\n')
        with patch.object(t, 'time') as clock:
            clock.clock_gettime.return_value = 6
            self.assertEqual(t.queue_seconds(log), 5)


if __name__ == '__main__':
    unittest.main()
