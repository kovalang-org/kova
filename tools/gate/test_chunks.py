"""Tests for case selection, chunk scheduling and coverage."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import redirect_stdout
import io
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Barrier
import unittest
from unittest.mock import Mock, patch

from batch import Gate, RetryFailed, Step, Support, batch, case_names, case_seconds, lane_rank, ordinary_rows, routing, sanitized_cases
from chunks import (PYTHON_RUNNER, CaseLanes, Lane, case_filter, case_paths, case_rows, case_runner, check_rows,
                    chunks, class_counts, run_chunk, select)
from test_verdicts import sequential


# A run's commands at once (batch.host_slots: the machine's CPUs).
COMMANDS = 6


class Chunks(unittest.TestCase):
    def test_discover_cases_before_checking_the_snapshot(self):
        files = ('tests/cases/README.md', 'tests/cases/programs/hello/expected.txt', 'tests/cases/programs/new_case/src/main.kova', '')
        self.assertEqual(case_names('\0'.join(files)), {'hello', 'new_case'})

    def test_case_names_cannot_shadow_another_subject(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        for subject in ('a', 'b'):
            case = root / 'tests/cases' / subject / 'example'
            case.mkdir(parents=True)
            (case / 'expected.txt').touch()
        with self.assertRaisesRegex(ValueError, 'duplicate case example'):
            case_paths(root)

    def test_streaming_hash_variants_stage_the_same_sources(self):
        # Each sanitizer build gets its own case and may run without its sibling.
        security = Path(__file__).resolve().parents[2] / 'tests/cases/security'

        def sources(case):
            src = security / case / 'src'
            return {p.relative_to(src): p.read_bytes() for p in src.rglob('*') if p.is_file()}

        self.assertEqual(sources('crypto_streaming'), sources('crypto_streaming_portable'))

    def test_scope_then_exact_chunks(self):
        names = ['tasks', 'simulated_tasks', 'hello', 'err_hello', 'cabi', 'unrelated']
        scope = select(names, ['hello', 'tasks'])
        self.assertEqual(list(chunks(scope, 2)), [['err_hello', 'hello'], ['simulated_tasks', 'tasks']])
        self.assertEqual(list(chunks(reversed(sorted(scope)), 2)), list(chunks(scope, 2)))

    def test_a_filter_part_after_equals_selects_that_name_alone(self):
        names = ['hello', 'err_hello', 'hello_world', 'tasks']
        self.assertEqual(select(names, ['=hello', 'task']), {'hello', 'tasks'})
        self.assertEqual(select(names, ['=', '', '=ell']), set())

    def test_a_user_filter_takes_case_paths_and_refuses_a_part_that_selects_no_case(self):
        paths = {name: Path('tests/cases', subject, name)
                 for subject, name in [('programs', 'hello'), ('c-abi', 'cabi'), ('modules', 'err_deps')]}
        self.assertEqual(case_filter(['hell', '=cabi', 'c-abi/cabi', './tests/cases/modules/err_deps/'], paths),
                         ['hell', '=cabi', '=cabi', '=err_deps'])
        for parts, unmatched in [(['hello', 'nope'], 'nope'), (['=hell'], '=hell'), (['modules/cabi'], 'modules/cabi'),
                                 (['c-abi/cabi/x', 'c-abi/cab'], 'c-abi/cabi/x, c-abi/cab'), (['c-abi'], 'c-abi')]:
            with self.subTest(parts=parts), self.assertRaises(ValueError) as error:
                case_filter(parts, paths)
            self.assertIn(f'no case under tests/cases/ matches {unmatched}: ', str(error.exception))
            self.assertIn('`=NAME`', str(error.exception))

    def test_dispatch_shares_workers_across_lanes_and_keeps_exact_coverage(self):
        both = Barrier(2, timeout=5)
        lanes = [Lane('first', {'a', 'b'}, 1), Lane('second', {'c', 'd'}, 1)]
        order = []

        def invoke(gate, lane, label, targets, jobs):
            case, = targets
            order.append((lane.name, case))
            if case in ('a', 'c'):
                both.wait()
            self.assertEqual(jobs, 3)
            return {case: {'case': case}}, {'d'} & {case}, ['red'] if case == 'd' else []

        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            root = Path(tmp)
            gate = Gate(root, {}, 'commit')
            out = io.StringIO()
            with ThreadPoolExecutor(2) as pool, patch('chunks.run_chunk', side_effect=invoke), redirect_stdout(out):
                rows = CaseLanes(gate, lanes, 3).run(pool)
                self.assertEqual({lane: set(group) for lane, group in rows.items()},
                                 {'first': {'a', 'b'}, 'second': {'c', 'd'}})
                self.assertEqual(gate.verdicts['second'], ('FAIL', ['red']))
            # Only the red chunk prints: where its log is and why; no case lists.
            self.assertEqual(out.getvalue(), f'FAIL second/0003  log: {gate.artifacts / "second/0003.log"}\n  red\n')
            order.clear()
            retry = Gate(root, {}, 'fix', verbose=True)
            out = io.StringIO()
            with ThreadPoolExecutor(2) as pool, patch('chunks.run_chunk', side_effect=invoke), redirect_stdout(out):
                with self.assertRaisesRegex(RetryFailed, 'second: previous failure'):
                    CaseLanes(retry, lanes, 3).retry()
            self.assertEqual(order, [('second', 'd')])
            self.assertEqual(out.getvalue().splitlines()[0], 'second/0000: d')

    def test_supplemental_lane_rejects_missing_or_repeated_chunks(self):
        lane = Lane('checking-heap', {'a', 'b'}, 1, 'checked-heap')
        for rows in (({'a': {}}, {}), ({'a': {}}, {'a': {}, 'b': {}})):
            with TemporaryDirectory() as tmp, ThreadPoolExecutor(1) as pool:
                gate = Gate(Path(tmp), {}, 'commit')
                with patch('chunks.run_chunk', side_effect=[(r, set(), []) for r in rows]):
                    CaseLanes(gate, [lane], 1).run(pool)
                self.assertTrue(gate.failed(lane.name))

    def run_batch(self, root, *, full=False, lanes=None):
        gate = Mock(root=root, directory=root, tmp=root, artifacts=root / 'run', prefix=root / 'release',
                    commands=COMMANDS, build_slots=1,
                    tools={'zig': Path('/usr/bin/zig')}, config={
            'base': 'base', 'heap_filter': ['hello'], 'sanitized_filter': ['hello'],
            'full': full, 'lanes': routing().gate_lanes(None, full=True) if full else lanes or {},
            'ownership_fuzz': 4 * full,
        })
        paths = '\0'.join(f'tests/cases/programs/{case}/expected.txt' for case in sorted(p.name for p in (root / 'tests/cases/programs').iterdir()))
        gate.needs = {}
        gate.rank = lane_rank(gate.config)
        classes = {name: {'class': 'host-only' if name == 'unrelated' else 'eligible'} for name in case_names(paths)}
        # With a route to the Mac, which plans the target lanes on x86-64 Linux.
        with (patch.dict('os.environ', KOVA_REMOTE_HOST='mac'),
              patch('batch.git', side_effect=[f'100644 {"a" * 40} 0\tsrc/main.zig\0', paths, '']),
              patch('batch.Support.at', return_value=Support(test_slow=False, probe_tier=False)),
              patch('batch.dispatch', side_effect=sequential),
              patch('batch.python_tests', return_value=True), patch('batch.kova_check', return_value=True),
              patch('batch.pack_cases', return_value=True) as packed,
              patch('batch.target_lane', return_value=True) as target,
              patch('batch.case_classes', return_value=classes),
              patch('batch.soundness_checks'),
              patch('batch.ThreadPoolExecutor', wraps=ThreadPoolExecutor) as pool,
              patch('batch.CaseLanes') as run):
            run.side_effect = lambda g, lanes, jobs: Mock(run=lambda pool: {
                lane.name: {n: classes[n] for n in lane.names} for lane in lanes})
            gate.failed.return_value = False
            batch(gate)
        self.assertEqual({c.args[3] for c in packed.call_args_list}, {'std-pack', 'std-pack-diff', 'std-prefix-diff'} if full else set())
        for call in packed.call_args_list:
            self.assertEqual(call.args[1], root / 'std-pack')
            self.assertEqual(gate.needs[call.args[3]], {'std-pack-build'})
        gate.targets = [c.args[1] for c in target.call_args_list]
        gate.target_calls = target.call_args_list
        # Case chunks may fill every slot of the run.
        pool.assert_called_once_with(max_workers=COMMANDS)
        self.assertEqual(run.call_args.args[2], 3)
        return gate, {lane.name: lane for lane in run.call_args.args[1]}

    def test_ordinary_inventory_rejects_overlap_drop_and_swapped_partitions(self):
        coverage = {'cases': {'a': 1}, 'cases-diagnostics': {'b': 2}}
        partial = coverage | {'cases': {}}
        self.assertEqual(ordinary_rows(partial, set(coverage), {'a'}, {'b'}, None, {'cases'}), {'b': 2})
        for lanes in (set(coverage), {'cases'}, {'cases-diagnostics'}):
            wanted = {n: v for lane in lanes for n, v in coverage[lane].items()}
            self.assertEqual(ordinary_rows(coverage, lanes, {'a'}, {'b'}, None), wanted)
            for lane in lanes:
                swapped = {'b': 2} if lane == 'cases' else {'a': 1}
                for wrong in ({}, {'a': 1, 'b': 2}, swapped):
                    with self.assertRaisesRegex(ValueError, lane):
                        ordinary_rows(coverage | {lane: wrong}, lanes, {'a'}, {'b'}, None)

    def test_full_covers_executable_cases_bench_and_native_accept(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            root = Path(tmp)
            expected = {'hello': 'pass  main.test.kova "test"\n', 'err_hello': 'error[x]\n', 'unrelated': 'pass  main.test.kova "test"\n'}
            for case, oracle in expected.items():
                (root / 'tests/cases/programs' / case).mkdir(parents=True)
                (root / 'tests/cases/programs' / case / 'expected.txt').write_text(oracle)
            scope = {'hello', 'unrelated'}
            gate, full = self.run_batch(root, full=True)
            self.assertEqual(gate.needs['std-pack-build'], {'release-build'})
            self.assertEqual(gate.targets, ['linux-arm64', 'linux-arm64-16k', 'macos-arm64'])
            self.assertFalse(any(c.kwargs['sample'] for c in gate.target_calls))  # full: every case
            self.assertEqual((full['sanitized-runtime'].names, full['sanitized-runtime'].size), (scope, 9))
            self.assertEqual((full['written-static'].names, full['written-static'].size), (scope, 48))
            self.assertEqual(full['checking-heap'].size, 24)
            self.assertEqual((full['cases'].names, full['cases'].size), (scope, 18))
            self.assertEqual((full['cases-diagnostics'].names, full['cases-diagnostics'].size), ({'err_hello'}, 42))
            for lane in full.values():
                self.assertEqual({name for chunk in chunks(lane.names, lane.size) for name in chunk}, lane.names)
            self.assertEqual((full['checking-heap'].names, full['checking-heap'].route), ({'hello'}, 'checked-heap'))
            bench = next(c for c in gate.check.call_args_list if c.args[0] == 'bench-lox')
            self.assertEqual(bench.args[1][2:], ['lox', root / 'release/bin/kova', root / 'bench-lox'])
            native_accept = {c.args[0]: c.args[1][2:] for c in gate.check.call_args_list
                             if c.args[0].startswith('native-accept-')}
            traced = ['--installed', root / 'release/bin/kova']
            self.assertEqual(native_accept, {'native-accept-dev': traced,
                                             'native-accept-release': [*traced, '--release']})

    def test_main_tier_runs_only_the_always_on_lanes_without_triggers(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            root = Path(tmp)
            (root / 'tests/cases/programs/hello').mkdir(parents=True)
            (root / 'tests/cases/programs/hello/expected.txt').write_text('pass  main.test.kova "test"\n')
            gate, lanes = self.run_batch(root)
            self.assertEqual(set(lanes), {'cases', 'cases-diagnostics', 'checking-heap'})
            for name in ('cases', 'cases-diagnostics'):
                self.assertEqual(lanes[name].env['KOVA_INTERNAL_CONTAIN'], '1')
                self.assertEqual(lanes[name].env.get('KOVA_CACHE_VERIFY'), '1')
            self.assertEqual(lanes['cases-diagnostics'].env['CC'], 'gcc')
            self.assertEqual(gate.targets, ['linux-arm64', 'macos-arm64'])
            # main: the macOS lane over its sample, the others whole.
            self.assertEqual({c.args[1]: c.kwargs['sample'] for c in gate.target_calls},
                             {'linux-arm64': False, 'macos-arm64': True})
            self.assertEqual([c.args[0] for c in gate.check.call_args_list],
                             ['zig-fmt', 'debug-units', 'release-build', 'case-containment', 'difftest', 'check-docs', 'c-table-parity'])
            release = gate.check.call_args_list[2]
            self.assertEqual(release.kwargs['kind'], 'build')
            self.assertIsNone(release.kwargs.get('suite_cap'))
            skipped = {c.args[0] for c in gate.skip.call_args_list}
            self.assertEqual(skipped, {'sanitized-runtime', 'written-static', 'test-slow',
                                       'native-probes', 'release-units', 'native-accept', 'bench', 'tls-suites',
                                       'incremental', 'check-cache', 'fragment-cache', 'hand-probes', 'ownership-fuzz', 'value-fuzz', 'matrix', 'release-compile', 'facts',
                                       'facts-probes', 'facts-matrix', 'facts-value', 'core-acceptance', 'core-lox',
                                       'linux-arm64-16k', 'runtime-conformance', 'std-pack-build', 'std-pack', 'std-pack-diff', 'std-prefix-diff'})

    def test_compile_sweep_runs_only_its_lane_over_the_scope(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            case = root / 'tests/cases/programs/hello'
            case.mkdir(parents=True)
            (case / 'expected.txt').write_text('pass  main.test.kova "test"\n')
            g = Mock(root=root, directory=root, artifacts=root / 'run', prefix=root / 'release',
                     tmp=root, commands=COMMANDS, config={'base': 'base', 'only': 'release-compile',
                             'full': True, 'development_groups': ['release-compile'], 'lanes': {'release-compile': ['full']}, 'heap_filter': []})
            g.failed.return_value = False
            with (patch('batch.git', side_effect=['tests/cases/programs/hello/expected.txt\0', '']),
                  patch('batch.Support.at', return_value=Support(False, False)),
                  patch('batch.dispatch', side_effect=sequential), patch('batch.CaseLanes') as run):
                run.return_value.run.return_value = {}
                g.needs = {}
                batch(g)
            self.assertEqual(run.call_args.args[1], [Lane('release-compile', {'hello'}, 24, 'release-compile')])
            containment, = g.check.call_args_list
            self.assertEqual(containment.args[0], 'case-containment')
            self.assertIn(PYTHON_RUNNER, containment.args[1])

    def test_case_classes_accept_previous_inventory_rows(self):
        rows = [{'class': 'eligible'}, {'class': 'host-only', 'old': 'ignored'}]
        self.assertEqual(class_counts(rows), {'eligible': 1, 'host-only': 1, 'sanitizer-only': 0})
        with self.assertRaisesRegex(ValueError, 'invalid case class'):
            class_counts([{'class': 'unknown'}])

    def test_sanitized_cases_are_the_filter_and_changed_executable_cases(self):
        # Host and explicit-sanitizer fixtures ran in the ordinary pass; the runner leaves
        # those actions to it, so their cases no longer join this lane by class.
        executable = {'hello', 'tasks', 'changed', 'cabi', 'mixed'}
        self.assertEqual(sanitized_cases(executable, ['tasks'], {'changed', 'diagnostic'}), {'tasks', 'changed'})
        # The full tier adds them back by class, not every case.
        classes = {'cabi': {'class': 'host-only'}, 'mixed': {'class': 'sanitizer-only'},
                   'hello': {'class': 'eligible'}, 'gone': {'class': 'host-only'}}
        self.assertEqual(sanitized_cases(executable, ['tasks'], set(), classes), {'tasks', 'cabi', 'mixed'})

    def test_only_supplemental_modes_accept_not_run(self):
        for status in (None, 'fail', 'decline'):
            rows = {'hello': {'class': 'eligible', 'status': status}}
            self.assertTrue(check_rows(rows, None))
            self.assertTrue(check_rows(rows, 'checked-heap'))
        rows = {'hello': {'class': 'sanitizer-only', 'status': 'pass'}}
        self.assertFalse(check_rows(rows, None))
        rows['hello']['status'] = 'not-run'
        self.assertTrue(check_rows(rows, None))
        self.assertFalse(check_rows(rows, 'checked-heap'))
        # A case its `targets:` mark skips is not run on every route.
        self.assertFalse(check_rows(rows, None, {'hello'}))
        self.assertTrue(check_rows(rows, None, {'other'}))
        rows['hello']['status'] = 'fail'
        self.assertTrue(check_rows(rows, None, {'hello'}))

    def test_retry_only_failed_rows_when_command_and_rows_agree(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            gate = Gate(Path(tmp), {'tier': 'full'}, 'commit')
            lane = Lane('cases', {'a', 'b'}, 2)
            rows = {'a': {'class': 'eligible', 'status': 'pass'},
                    'b': {'class': 'eligible', 'status': 'fail'}}
            for rc, expected in [(1, {'b'}), (0, {'a', 'b'})]:
                step = Step('cases', '001', rc, 1, 1, [f'cases: 2 cases, {rc} failed'])
                with patch.object(gate, 'run', return_value=step), patch('chunks.case_rows', return_value=rows):
                    _, retry, errors = run_chunk(gate, lane, '001', sorted(lane.names), 2)
                self.assertEqual(retry, expected)
                self.assertTrue(errors)

    def test_release_sweep_requests_lowering_checks_without_changing_other_groups(self):
        with TemporaryDirectory() as tmp:
            gate = Gate(Path(tmp), {'tier': 'main'}, 'commit')
            for cfg in ({}, {'compiler': 'development'}, {'tier': 'full', 'development_groups': ['release-compile']}):
                gate.config = cfg
                for route in (None, 'checked-heap', 'release-compile'):
                    lane = Lane(route or 'cases', {'hello'}, 1, route)
                    with patch.object(gate, 'run', side_effect=InterruptedError) as run, self.assertRaises(InterruptedError):
                        run_chunk(gate, lane, '001', ['hello'], 1)
                    self.assertEqual('--verify-lowered' in run.call_args.args[2],
                                     bool(cfg) and route == 'release-compile')
                    if cfg.get('development_groups'):
                        binary = gate.candidate if route == 'release-compile' else gate.prefix / 'bin/kova'
                        self.assertIn(binary, run.call_args.args[2])

    def test_release_sweep_uses_python_on_main_branch_and_full(self):
        gate = Mock(config=dict(tier='main', full=True, branch=True), prefix=Path('release'))
        installed = [gate.prefix / 'bin/cases']
        for tier in ('main', 'full'):
            gate.config['tier'] = tier
            self.assertIn(PYTHON_RUNNER, case_runner(gate, 'release-compile'))
            for mode in (None, 'checked-heap', 'sanitized-runtime', 'written-static'):
                if tier == 'main':
                    self.assertIn(PYTHON_RUNNER, case_runner(gate, mode))
                else:
                    self.assertEqual(case_runner(gate, mode), installed)

    def test_chunk_retries_only_after_checking_its_siblings_actions(self):
        with TemporaryDirectory() as tmp:
            gate = Gate(Path(tmp), {'tier': 'main'}, 'commit')
            gate.root = Path(tmp)
            (gate.artifacts / "cases").mkdir()
            for name in ('a', 'ab', 'b'):
                case = gate.root / 'tests/cases/programs' / name
                case.mkdir(parents=True)
                (case / 'expected.txt').write_text('exit: 0\n')
            lane = Lane('cases', {'a', 'b'}, 2)
            cost = dict(cpu_us=1, wall_us=2)
            actions = [dict(kind=kind, cost=cost) for kind in ('test_default', 'format')]

            def run(name, label, argv, *, prepare, evidence, **kwargs):
                prepare()
                self.assertEqual(argv[2].name, 'check_cases.py')
                self.assertEqual(argv[3], gate.tmp / 'candidate/bin/kova')
                self.assertEqual({p.name for p in argv[4].iterdir()}, lane.names)
                self.assertIn('--mode=ordinary', argv)
                passed = {'class': 'eligible', 'status': 'pass', 'timing': dict(cost, actions=actions)}
                gate.write_jsonl(evidence[0], [
                    dict(passed, case='a', timing=dict(cost, actions=chosen)),
                    dict(passed, case='b', status='fail' if failed else 'pass')])
                if truncated:
                    evidence[0].write_bytes(evidence[0].read_bytes().rstrip())
                return Step(name, label, failed, 1, 1, [f'cases: 2 cases, {failed} failed'])

            with patch.object(gate, 'run', side_effect=run):
                for config in ({'shard': 'cases-1'}, {}, {'compiler': 'external', 'only': 'cases'},
                               {'tier': 'full', 'compiler': None, 'development_groups': ['cases']}):
                    gate.config = dict(tier='main', compiler='development') | config
                    if config.get('development_groups'):
                        actions[0]['compiler_flags'] = ['--internal-verify-lowered', '--release', '--fixes']
                    for failed, chosen, truncated, expected in (
                            (0, actions, False, set()), (0, actions[:-1], False, lane.names),
                            (1, actions, False, {'b'}), (1, actions[:-1], False, lane.names),
                            (1, actions + actions[-1:], False, lane.names), (1, actions, True, lane.names),
                            (1, [None], False, lane.names)):
                        with self.subTest(config=config, failed=failed, chosen=chosen, truncated=truncated):
                            _, retry, errors = run_chunk(gate, lane, '001', sorted(lane.names), 2)
                            self.assertEqual(retry, expected, errors)
                            self.assertEqual(bool(errors), bool(expected), errors)

    def test_exact_receipt_coverage(self):
        with TemporaryDirectory(prefix='kova-gate-tests.', dir='/var/tmp') as tmp:
            path = Path(tmp) / 'cases.jsonl'
            path.write_text(json.dumps({'case': 'hello'}) + '\n')
            self.assertEqual(case_rows(path, ['hello']), {'hello': {'case': 'hello'}})
            with self.assertRaisesRegex(ValueError, 'missing.*hellos.*unexpected.*hello'):
                case_rows(path, ['hellos'])
            path.write_text(path.read_text() * 2)
            with self.assertRaisesRegex(ValueError, 'duplicate case hello'):
                case_rows(path, ['hello'])

    def test_optional_case_timings(self):
        row = {'timing': {'wall_us': 48_000, 'cpu_us': 90_000}}
        self.assertEqual(case_seconds(row, 'wall'), 0.048)
        self.assertAlmostEqual(case_seconds(row, 'cpu'), 0.09)
        self.assertIsNone(case_seconds({'case': 'hello'}, 'wall'))
        self.assertIsNone(case_seconds({'timing': {'wall_us': 0, 'cpu_us': None}}, 'cpu'))


if __name__ == '__main__':
    unittest.main()
