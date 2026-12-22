"""Exercise the compiler arguments of the actual lane commands without building the suites."""

from contextlib import redirect_stdout
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import batch
import check_cases
import chunks
from test_test_cli import FastCheckout


CANDIDATE = batch.CANDIDATE_LANES


def executable(path, name, rc):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f'#!/bin/sh\nif [ "$1" = --version ]; then echo "kova {name}"; exit 0; fi\nexit {rc}\n')
    path.chmod(0o755)


class Candidate(unittest.TestCase):
    def test_every_lane_has_a_role(self):
        other = {'python-tests', 'compiler-package', 'runtime-conformance', 'case-containment', 'case-classes',
                 'linux-arm64', 'linux-arm64-16k', 'macos-arm64'}
        self.assertEqual(set(batch.available_lanes('full')), CANDIDATE | other)
        self.assertFalse(CANDIDATE & other)

    def test_only_the_recorded_receipts_name_zig(self):
        """No lane of a tier needs Zig; the one that does runs by name alone, and no whole plan claims it."""
        self.assertEqual(set(batch.available_lanes('main')) - set(batch.available_lanes('full')), {'compiler-receipts'})
        for tier in ('main', 'full'):
            for shard in (None, *batch.SHARDS):
                cfg = dict(batch.development_roles(None), tier=tier, full=tier == 'full', shard=shard, base='base',
                           lanes=dict.fromkeys(batch.routing().GATE_TRIGGERED, []), heap_filter=[], sanitized_filter=[])
                self.assertNotIn('compiler-receipts', batch.plan(cfg))

    def test_main_kova_check_runs_the_candidate_with_the_python_runner(self):
        self.enterContext(patch.object(batch.target_cases(), 'host_target', return_value='linux-x86_64'))
        with TemporaryDirectory() as tmp:
            g = batch.Gate(Path(tmp), dict(tier='main', compiler='development', shard='checks'), 'commit')
            step = batch.Step('kova-check', 'run', 0, 1, 1, ['cases: cgroup v2 containment ready'])
            with patch.object(g, 'run', return_value=step) as run, patch('check_cases.validate', return_value=[]):
                self.assertTrue(batch.kova_check(g, {'hello': Path(tmp)}))
            runner = [batch.sys.executable, '-B', chunks.PYTHON_RUNNER]
            containment, check, std = (call.args[2] for call in run.call_args_list)
            self.assertEqual(containment, [*runner, '--check-cgroups'])
            self.assertEqual(check[:4], [*runner, g.candidate])
            self.assertEqual(std, [g.candidate, 'check', '--release', '--std=lib/std', 'lib/std'])

    def test_native_and_nested_facts_probes_inherit_the_same_verified_pair(self):
        with TemporaryDirectory() as tmp, patch.object(batch.target_cases(), 'DELEGATED', []):
            g = batch.Gate(Path(tmp), batch.development_roles(None), 'commit')
            executable(g.candidate, 'candidate', 0)
            fixture = g.candidate.with_name('kova-threads')
            executable(fixture, 'threads', 0)
            g.threaded = batch.verify_switch.digest(fixture)
            check = ('import hashlib, os, sys; from pathlib import Path; '
                     'assert os.environ["KOVA_INTERNAL_VERIFY_LOWERED"] == "1"; '
                     'assert os.environ["KOVA_PROBE_THREADS"] == hashlib.sha256(Path(sys.argv[1]).with_name("kova-threads").read_bytes()).hexdigest()')
            for lane, label in [('native-probes', 'run'), ('facts-probes', 'native')]:
                step = g.run(lane, label, [sys.executable, '-c', check, g.candidate])
                self.assertEqual(step.rc, 0)
                self.assertIn(g.threaded, g.compilers[lane][1])
                self.assertIn('source=commit', g.compilers[lane][1])
            self.assertNotIn('KOVA_INTERNAL_VERIFY_LOWERED', g.env)
            fixture.write_bytes(g.candidate.read_bytes())
            with self.assertRaisesRegex(ValueError, 'compiler changed'):
                g.verify_compilers()

    def test_missing_or_changed_candidate_cannot_pass(self):
        with TemporaryDirectory() as tmp:
            g = batch.Gate(Path(tmp), {'compiler': 'external'}, 'commit')
            g.finish('cases')
            with self.assertRaisesRegex(ValueError, 'no candidate'):
                g.verify_compilers()
            path = g.candidate
            executable(path, 'first', 0)
            g.record_compiler('cases', path)
            executable(path, 'second', 0)
            with self.assertRaisesRegex(ValueError, 'compiler changed'):
                g.verify_compilers()

    def test_a_lane_that_ran_another_compiler_cannot_pass(self):
        for lane in sorted(batch.COMPILER_LANES):
            with self.subTest(lane=lane), TemporaryDirectory() as tmp:
                g = batch.Gate(Path(tmp), dict(tier='main', compiler='development', only=lane), 'commit')
                other = g.tmp / 'other/bin/kova'
                g.compiler_roles[other] = 'zig-reference'
                if lane in CANDIDATE:
                    with self.assertRaisesRegex(ValueError, 'expected the candidate'):
                        g.run(lane, 'run', [other, 'check'])
                g.finish(lane)
                with self.assertRaisesRegex(ValueError, f'{lane}: no candidate compiler recorded'):
                    g.verify_compilers()

    def test_corpus_census_rejects_wrong_subject_and_empty_success(self):
        lane = 'facts'
        with TemporaryDirectory() as tmp, patch.object(batch.target_cases(), 'DELEGATED', []):
            g = batch.Gate(Path(tmp), batch.development_roles(lane), 'commit')
            executable(g.candidate, 'candidate', 0)
            runtime = g.candidate.with_name('kova-runtime')
            runtime.mkdir()
            g.candidate_env = {'KOVA_SELFHOST_RUNTIME_BIN': str(g.tmp / 'other/bin')}
            with self.assertRaisesRegex(ValueError, 'wrong candidate runtime'):
                batch.facts_census(g, {})
            g.candidate_env['KOVA_SELFHOST_RUNTIME_BIN'] = str(runtime.parent)
            g.root = g.tmp
            (g.root / 'tools').mkdir()
            (g.root / 'tools/facts_check.py').touch()
            with patch('batch.verify_switch.runtime', return_value=g.candidate_env), redirect_stdout(io.StringIO()):
                self.assertFalse(batch.facts_census(g, {}))
            self.assertIn('identity.json', str(g.verdicts[lane]))

    def test_value_census_requires_adjacent_bootstrap_runtime_and_fresh_reports(self):
        lane = 'facts-value'
        with TemporaryDirectory() as tmp, patch.object(batch.target_cases(), 'DELEGATED', []):
            g = batch.Gate(Path(tmp), batch.development_roles(lane), 'commit')
            executable(g.candidate, 'candidate', 0)
            runtime = g.candidate.with_name('kova-runtime')
            runtime.mkdir()
            g.candidate_env = {'KOVA_SELFHOST_RUNTIME_BIN': str(g.tmp / 'other/bin')}
            with self.assertRaisesRegex(ValueError, 'wrong candidate runtime'):
                batch.facts_value(g)
            g.candidate_env['KOVA_SELFHOST_RUNTIME_BIN'] = str(runtime.parent)
            summary = ('value-fuzz: generator abc, seeds 0..199: 200 programs, 200 passed, '
                       '0 declined (known), 0 findings, 0 slips; 1 CPU-s, 1 s wall')
            with (patch('batch.verify_switch.runtime', return_value=g.candidate_env),
                  patch('batch.facts_check.value_command', return_value=['printf', '%s\n', summary, g.candidate]),
                  redirect_stdout(io.StringIO())):
                self.assertFalse(batch.facts_value(g))
            self.assertIn('identity.json', str(g.verdicts[lane]))

    def test_lox_refuses_wrong_assets_and_zero_exit_without_fresh_actions(self):
        lane = 'core-lox'
        with (TemporaryDirectory() as tmp, patch.object(batch.target_cases(), 'DELEGATED', []),
              batch.in_checkout(Path(tmp)), redirect_stdout(io.StringIO())):
            g = batch.Gate(Path(tmp), batch.development_roles(lane), 'commit')
            executable(g.candidate, 'candidate', 0)
            g.candidate.with_name('kova-runtime').mkdir()
            g.candidate_env = {'KOVA_SELFHOST_RUNTIME_BIN': str(g.tmp / 'other/bin')}
            checks = {}
            batch.route_checks(g, g.candidate, checks, {lane}, {})
            with self.assertRaisesRegex(ValueError, 'wrong candidate runtime'):
                checks[lane]()
            g.candidate_env['KOVA_SELFHOST_RUNTIME_BIN'] = str(g.candidate.parent)
            (g.root / 'tools').mkdir()
            (g.root / 'tools/core_lox.py').touch()
            receipt = g.artifacts / lane / 'lox.json'
            receipt.write_text('stale')
            with patch('batch.verify_switch.runtime', return_value=g.candidate_env):
                self.assertFalse(checks[lane]())
            self.assertFalse(receipt.exists())
            self.assertIn('lox.json', str(g.verdicts[lane]))

    def test_core_compares_the_candidate_with_its_own_llvm_c(self):
        with TemporaryDirectory() as tmp, patch.object(batch.target_cases(), 'DELEGATED', []):
            g = batch.Gate(Path(tmp), batch.development_roles('core'), 'commit')
            executable(g.candidate, 'candidate', 0)
            g.tools = {'clang': g.candidate}
            checks = {}
            batch.route_checks(g, g.candidate, checks, {'core'}, {})
            with (patch.object(g, 'run', return_value=batch.Step('core', 'check', 0, 1, 1, [])) as run,
                  redirect_stdout(io.StringIO())):
                self.assertFalse(checks['core']())  # a passing exit without its verdict lines
            argv = run.call_args.args[2]
            self.assertEqual(argv[argv.index('--own-llvm') - 2], g.candidate)

    def test_single_lanes_dispatch_with_the_bootstrapped_compiler_alone(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        (root / 'expected.txt').touch()
        self.enterContext(patch.object(batch.target_cases(), 'host_target', return_value='linux-x86_64'))

        def bootstrap(checkout, out, sha, *, mode, cross, threaded):
            self.assertFalse(threaded)
            self.assertEqual((mode, cross), ('hosted', True))
            out.mkdir()
            (out / 'builder.txt').write_text('seed')
            (out / 'kova-runtime').mkdir()
            (out / 'kova').write_bytes(b'\x7fELF')
            return out / 'kova', {'KOVA_SELFHOST_RUNTIME_ID': 'runtime'}

        def dispatch(g, jobs, needs, stops):
            expected = {only}
            if only in batch.CASE_LANES:
                expected = {'case-containment', 'case lanes'}
                if only in (*batch.ORDINARY, 'sanitized-runtime'):
                    expected.add('case-classes')
                self.assertIn(chunks.PYTHON_RUNNER, jobs['case-containment'].args[1])
            if only == 'facts':
                expected.add('case-containment')
                self.assertIn(chunks.PYTHON_RUNNER, jobs['case-containment'].args[1])
            if only == 'native-accept':
                expected = {'native-accept-dev', 'native-accept-release'}
                for lane, job in jobs.items():
                    flags = ['--release'] if lane.endswith('-release') else []
                    self.assertEqual(job.args[1][2:], ['--installed', g.candidate, '--verify-lowered', *flags])
            if only == 'bench':
                expected = {f'bench-{name}' for name in batch.BENCHMARKS}
                for lane, job in jobs.items():
                    self.assertEqual(job.args[1][2:], [lane.removeprefix('bench-'), g.candidate,
                                                       g.tmp / lane, '--verify-lowered'])
                validate = jobs['bench-sieve'].keywords['validate']
                rows = ['bench: sieve dev: pass', 'bench: sieve release: pass']
                self.assertFalse(any(validate(rows)))
                self.assertTrue(any(validate(rows[:1])))
            self.assertEqual(g.candidate_env, {'KOVA_SELFHOST_RUNTIME_ID': 'runtime'})
            self.assertEqual(g.env['KOVA_SELFHOST_RUNTIME_ID'], 'runtime')  # not the ambient one
            self.assertNotIn('KOVA_SELFHOST_STD_SOURCE', g.env)
            self.assertEqual(set(jobs), expected)
            self.assertEqual({p.name for p in g.candidate.parent.iterdir()}, {'kova', 'kova-runtime'})
            self.assertTrue(g.candidate.with_name('kova-runtime').is_dir())

        main = (*batch.ORDINARY, 'kova-check', 'c-table-parity', 'compiler-package', 'check-docs',
                'ownership-fuzz', 'value-fuzz')
        full = (*batch.CASE_LANES, 'difftest', 'facts', 'facts-matrix', 'facts-value', 'bench', 'hand-probes', 'matrix',
                'native-accept', 'core', 'core-acceptance', 'core-lox', *batch.STD_CASES, 'build-pairs')
        for tier, only in [('main', lane) for lane in main] + [('full', lane) for lane in full]:
            cfg = dict(batch.development_roles(only), tier=tier, full=tier == 'full', only=only, builder={'archive': 'seed'},
                       base='base', lanes={only: ['--only']}, ownership_fuzz=1, all_cases=True, heap_filter=[])
            files = ['tests/cases/programs/hello/expected.txt\0'] if only in (*batch.CASE_LANES, 'kova-check', 'facts', *batch.STD_CASES) else []
            with (self.subTest(tier=tier, only=only), redirect_stdout(io.StringIO()), patch('batch.headline'),
                  patch.dict(os.environ, KOVA_SELFHOST_STD_SOURCE='other', KOVA_SELFHOST_RUNTIME_ID='other'),
                  patch('batch.verify_switch.bootstrap', bootstrap), patch.object(batch.Gate, 'preflight'),
                  patch('batch.case_paths', return_value={'hello': root}),
                  patch('batch.git', side_effect=[*files, 'commit', '']), patch('batch.dispatch', wraps=dispatch) as run):
                self.assertEqual(batch.execute(root / tier / only, cfg, None, 'commit'), 'pass')
                run.assert_called_once()

    def test_workers_dispatch_with_only_their_own_installs(self):
        self.enterContext(patch.object(batch.target_cases(), 'host_target', return_value='linux-x86_64'))

        def which(name, **_):
            self.assertNotEqual(name, 'zig')
            if shard != 'suites':  # it runs the TLS suites
                self.assertNotEqual(name, 'go')
            return '/bin/' + name

        schedule = batch.dispatch

        def dispatch(g, jobs, needs, stops):
            binary = g.candidate
            self.assertTrue(binary.with_name('kova-runtime').samefile(runtime))
            staged = {'kova', 'kova-runtime'} | ({'kova-threads'} if shard == 'probes' else set())
            self.assertEqual({path.name for path in binary.parent.iterdir()}, staged)
            if expected := {'checks': {'python-tests', 'kova-check'},
                            'probes': {'native-probes', 'difftest', 'c-table-parity'},
                            'suites': {'core', 'check-docs'}}.get(shard):
                self.assertEqual(set(jobs), expected)
            if shard == 'package':
                self.assertEqual(set(jobs), {'compiler-package'})
                schedule(g, jobs, needs, stops)
                package.assert_called_once_with(g, binary)
            if shard in ('package', 'probes'):
                deps.assert_called_once()
                self.assertEqual((deps.call_args.args[0], deps.call_args.kwargs), (g.root, {'stage': False}))
                self.assertEqual(g.env['XDG_CACHE_HOME'], str(bootstrap / 'cache'))
            else:
                deps.assert_not_called()

        for shard in ('package', 'checks', 'probes', 'suites', *batch.CASE_SHARDS):
            with self.subTest(shard=shard), TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / 'expected.txt').touch()
                installs = root / 'installs'
                bootstrap = installs / 'bootstrap'
                runtime = bootstrap / 'dev/bin/kova-runtime'
                runtime.mkdir(parents=True)
                binary = runtime.with_name('kova')
                binary.write_bytes(b'\x7fELF')
                if shard == 'probes':
                    executable(binary.with_name('kova-threads'), 'threads', 0)
                    (runtime / 'std.inputs').write_bytes(bytes(64))
                    (runtime / 'snapshot').mkdir()
                    batch.verify_switch.bind_driver(binary, runtime)
                    batch.verify_switch.bind_driver(binary.with_name('kova-threads'), runtime, 'driver-threads')
                (bootstrap / 'builder.txt').write_text('seed')
                cfg = dict(tier='main', shard=shard, compiler='development', base='base', lanes={'native-probes': []},
                           all_cases=True, tls_suites=True)
                files = ['tests/cases/programs/hello/expected.txt\0'] if shard == 'checks' or shard in batch.CASE_SHARDS else []
                imported = binary, {'KOVA_SELFHOST_RUNTIME_ID': 'runtime'}
                with (patch.dict(os.environ, RUNNER_TEMP=tmp), redirect_stdout(io.StringIO()), patch('batch.headline'),
                      patch('batch.verify_switch.import_install', return_value=imported) as load,
                      patch('preflight.shutil.which', which),
                      patch('batch.seed.compiler_deps') as deps,
                      patch('batch.check_tool_capabilities'),
                      patch('batch.case_paths', return_value={'hello': root}), patch('batch.git', side_effect=[*files, 'commit', '']),
                      patch('batch.compiler_package', return_value=True) as package,
                      patch('batch.dispatch', wraps=dispatch) as run):
                    self.assertEqual(batch.execute(root / shard, cfg, None, 'commit'), 'pass')
                    load.assert_called_once_with(batch.ROOT, bootstrap, 'commit')
                    run.assert_called_once()

    def test_full_sweep_requires_the_bootstrapped_compiler_assets_and_flag(self):
        with TemporaryDirectory() as tmp, patch.object(batch.target_cases(), 'DELEGATED', []):
            g = batch.Gate(Path(tmp), dict(batch.development_roles(None), tier='full'), 'commit')
            lane = 'release-compile'
            executable(g.candidate, 'verified', 0)
            runtime = g.candidate.with_name('kova-runtime')
            runtime.mkdir()
            digest = batch.verdicts.compiler_digest(g.candidate)
            g.bootstrap = dict(assets=batch.verify_switch.assets(g.candidate), compiler_sha256=digest)
            g.finish(lane)
            with self.assertRaisesRegex(ValueError, 'no candidate'):
                g.verify_compilers()
            for argv in ([g.candidate], [g.tmp / 'other/bin/kova', '--verify-lowered']):
                with self.assertRaisesRegex(ValueError, 'expected the candidate'):
                    g.run(lane, 'bad', argv)
                with self.assertRaisesRegex(ValueError, 'expected the candidate'):
                    g.run('matrix', 'token-0', argv)
                with self.assertRaisesRegex(ValueError, 'expected the candidate'):
                    g.run('facts-matrix', 'token-0', argv)
                with self.assertRaisesRegex(ValueError, 'expected the candidate'):
                    g.run('hand-probes', 'run', argv)
            g.bootstrap['compiler_sha256'] = 'wrong'
            with self.assertRaisesRegex(ValueError, 'differs from bootstrap'):
                g.run(lane, 'bad', [g.candidate, '--verify-lowered'])
            g.bootstrap['compiler_sha256'] = digest
            g.run(lane, 'verified', [g.candidate, '--verify-lowered'])
            g.verify_compilers()
            (runtime / 'std.inputs').touch()
            with self.assertRaisesRegex(ValueError, 'runtime changed'):
                g.verify_compilers()
            executable(g.candidate, 'different', 0)
            with self.assertRaisesRegex(ValueError, 'compiler changed'):
                g.verify_compilers()
            g.candidate.unlink()
            with self.assertRaises(FileNotFoundError):
                g.verify_compilers()

    def test_python_case_inventory_and_chunks_run_no_installed_runner(self):
        main = dict(tier='main', compiler='development')
        configs = [main, dict(main, shard='cases-1'), dict(main, compiler='external', only='cases')]
        configs.extend(dict(batch.development_roles(only), tier='full', only=only)
                       for only in (None, *batch.CASE_LANES))
        for config in configs:
            with (self.subTest(config=config), TemporaryDirectory() as tmp,
                  patch.object(batch.target_cases(), 'DELEGATED', [])):
                g = batch.Gate(Path(tmp), config, 'commit')
                g.root = Path(tmp)
                case = g.root / 'tests/cases/programs/example'
                case.mkdir(parents=True)
                (case / 'expected.txt').touch()
                executable(g.candidate.with_name('cases'), 'poison', 99)
                lane = chunks.Lane(config.get('only') or 'cases', {'example'}, 1)
                self.assertEqual(set(batch.case_classes(g, lane.names)), lane.names)
                self.assertEqual(set(g.identities), {chunks.PYTHON_RUNNER})

    def commands(self, g):
        # Stop each suite at its first compiler command, but still dispatch the
        # other lanes so a single refusal cannot hide a wrong compiler choice.
        commands = {}
        run = g.run

        def capture(lane, label, argv, **kwargs):
            binaries = [arg for arg in argv if isinstance(arg, Path) and arg.name == 'kova']
            if binaries:
                binary, = binaries
                self.assertEqual(commands.setdefault(lane, binary), binary)
                if lane in batch.CASE_LANES:
                    self.assertIn(chunks.PYTHON_RUNNER, argv)
                    self.assertEqual('--verify-lowered' in argv, batch.verify_lowered(g.config, lane))
                if lane == 'native-probes':
                    self.assertEqual(kwargs['env']['KOVA_PROBE_RELEASE'], str(binary))
                if g.config.get('compiler') and batch.group(lane) in CANDIDATE:
                    # Feed the real refusal back through each suite's own verdict logic.
                    probe = [binary, 'check']
                    probe += [flag for flag in ('--verify-lowered', '--verdict-only') if flag in argv]
                    step = run(lane, label, probe, env=kwargs.get('env'))
                    self.assertEqual(step.rc, 1, lane)
                    return step
            receipt = 'watchdog controls passed' if '--check-containment' in argv else 'cgroup v2 containment ready'
            return batch.Step(lane, label, 1 if binaries else 0, 1, 1, ['cases: ' + receipt])

        def dispatch(gate, jobs, needs, stops):
            for lane, job in jobs.items():
                if lane == 'case lanes' or batch.group(lane) in CANDIDATE:
                    job()

        paths = {}
        for name, text in [('hello', 'run: hello'), ('bad', 'error[x]')]:
            paths[name] = g.directory / name
            paths[name].mkdir()
            (paths[name] / 'expected.txt').write_text(text)
        files = ''.join(f'tests/cases/programs/{name}/expected.txt\0' for name in paths)
        with (patch('batch.git', side_effect=[files, '']), patch('batch.case_paths', return_value=paths),
              patch('batch.dispatch', side_effect=dispatch), patch.object(g, 'run', side_effect=capture)):
            batch.batch(g)
        self.assertEqual(set(map(batch.group, commands)), CANDIDATE)
        return commands

    def test_std_pack_runs_the_candidate_with_its_own_runtime(self):
        with TemporaryDirectory() as tmp:
            g = batch.Gate(Path(tmp), dict(batch.development_roles('std-pack'), tier='full'), 'commit')
            runner = [sys.executable, '-B', chunks.PYTHON_RUNNER]
            for argv in ([*runner, g.tmp / 'other/bin/kova', g.candidate], [g.candidate, *runner]):
                with self.assertRaisesRegex(ValueError, 'expected the candidate and Python case runner'):
                    g.run('std-pack', 'run', argv)
            g.candidate.with_name('kova-runtime').mkdir(parents=True)
            g.candidate_env = {'KOVA_SELFHOST_RUNTIME_BIN': str(g.tmp / 'other/bin')}
            with self.assertRaisesRegex(ValueError, 'wrong candidate runtime'):
                g.run('std-pack', 'run', [*runner, g.candidate])
            for lane in ('bench-example', 'native-accept-dev', 'native-accept-release'):
                with self.assertRaisesRegex(ValueError, 'lowered verification'):
                    g.run(lane, 'bad', [g.candidate])

    def test_check_lanes_without_installed_runners(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        self.enterContext(patch.object(batch.target_cases(), 'host_target', return_value='linux-x86_64'))
        self.enterContext(patch('batch.sys.platform', 'linux'))
        case = root / 'tests/cases/programs/hello'
        case.mkdir(parents=True)
        (case / 'expected.txt').write_text('exit: 0\n')
        (case / 'main.kova').touch()

        def guarded(jobs, cases, run):
            for path in cases:
                with TemporaryDirectory() as work:
                    yield path, (run(path, Path(work)), dict(cpu_us=1, wall_us=2))

        def invoke(argv, cwd, env):
            self.assertEqual(argv[0], kova)
            self.assertEqual(argv[-1], 'main.kova')
            self.assertNotIn('KOVA_INTERNAL_CHECK_CACHE', env)
            cache = Path(env['XDG_CACHE_HOME']) / 'kova'
            for name in ('obj', 'std-c', 'std-prefix', 'bodies'):
                self.assertTrue((cache / name).is_symlink())
            self.assertEqual(argv[1:3], ['check', '--release'])
            self.assertEqual(cwd, case)
            calls.append((argv[1], env.get('KOVA_CACHE'), env.get('KOVA_CACHE_VERIFY')))
            return 0, b'', b''

        def step(lane, label, argv, **kwargs):
            if label == 'std':
                return batch.Step(lane, label, 0, 1, 1, [])
            self.assertEqual(argv[:3], [sys.executable, '-B', batch.PYTHON_RUNNER])
            if label == 'containment':
                self.assertEqual(argv[3:], ['--check-cgroups'])
            log = io.StringIO()
            with (patch.object(sys, 'argv', list(map(str, argv[2:]))), redirect_stdout(log),
                  patch.dict(os.environ, kwargs.get('env', {}), clear=True)):
                rc = check_cases.main()
            return batch.Step(lane, label, rc, 1, 1, log.getvalue().splitlines())

        calls = []
        g = batch.Gate(root, {'full': True}, 'commit')
        g.root = root
        self.enterContext(patch.object(g, 'run', side_effect=step))
        self.enterContext(patch('case_watch.guarded', guarded))
        self.enterContext(patch('case_program.command', invoke))
        lane = 'kova-check'
        kova = g.candidate
        executable(kova, lane, 1)
        (g.artifacts / lane).mkdir()
        self.assertTrue(batch.kova_check(g, {'hello': case}))
        self.assertEqual(calls, [('check', None, None)])

    def test_a_refusing_compiler_fails_every_lane_that_tests_it(self):
        with (TemporaryDirectory() as tmp, redirect_stdout(io.StringIO()),
              patch.object(batch.target_cases(), 'DELEGATED', [])):
            root = Path(tmp)
            broken = root / 'kova'
            shutil.copy2(shutil.which('false'), broken)
            digest = hashlib.sha256(broken.read_bytes()).hexdigest()
            folder = root / 'run'
            folder.mkdir()
            cfg = dict(base='base', tier='full', full=True, lanes=batch.routing().gate_lanes(None, full=True), compiler=str(broken),
                       heap_filter=['hello'], sanitized_filter=['hello'], ownership_fuzz=1, slowest=1)
            g = batch.Gate(folder, cfg, 'commit')
            threads = broken.with_name('kova-threads')
            executable(threads, 'native threads', 0)
            with patch.object(batch.verify_switch, 'threaded_digest', return_value=batch.verify_switch.digest(threads)):
                g.stage_compiler(broken)
            g.candidate.with_name('kova-runtime').mkdir()
            broken.unlink()  # the original path no longer identifies the executable
            commands = self.commands(g)
            g.verify_compilers()
            g.report()
            saved = json.loads((folder / 'verdicts.json').read_text())
            report = (folder / 'REPORT.md').read_text()
            for lane, binary in commands.items():
                self.assertEqual(binary, g.candidate, lane)
                self.assertEqual(saved['lanes'][lane][0], 'FAIL', lane)
                line = saved['compilers'][lane][0]
                self.assertIn(line, report)
                self.assertTrue(line.startswith(f'compiler: candidate kova sha256={digest} version='), line)
            self.assertIn('candidate-threaded kova-threads', saved['compilers']['native-probes'][1])


class CompilerPackage(unittest.TestCase):
    def facts_inputs(self, g, fault):
        for case, checked, concrete, rows, actions, edges, transitions in (
                ('memory/dev_facts_cleanup_agreement', 4, 0, 48, 12, 22, 6),
                ('concurrency/dev_facts_task_list', 2, 21, 43, 33, 18, 16)):
            source = g.root / 'tests/cases' / case / 'main.kova'
            source.parent.mkdir(parents=True)
            # The fake compiler copies its input to the requested report directory.
            if concrete and fault == 'omit-specialization':
                concrete = 20
            counts = dict(checked=dict(expected=checked, exported=checked, validated=checked, rows=rows, actions=actions),
                          specialized=dict(expected=concrete, exported=concrete, validated=concrete, rows=0, actions=0))
            profile = dict(check_cpu_ns=1, obligation_bodies=checked, obligation_edges=edges,
                           obligation_transitions=transitions)
            if fault == 'facts-mismatch':
                counts['checked']['exported'] -= 1
            if fault == 'facts-profile':
                profile['obligation_bodies'] += 1
            if fault == 'facts-empty':
                profile['obligation_edges'] = 0
            if fault == 'facts-type':
                profile['obligation_transitions'] = float(transitions)
            work = g.tmp / 'compiler-package/facts' / case
            if fault == 'facts-input':
                work = g.root
            report = json.dumps(dict(input=str(work.resolve()), counts=counts, profile=profile))
            if fault == 'facts-duplicate':
                report = '{"counts": {}, ' + report[1:]
            source.write_text(report)

    def exercise(self, fault):
        root = Path(self.enterContext(TemporaryDirectory()))
        lane = 'compiler-package'
        g = batch.Gate(root, dict(base='base', compiler='development', only=lane), 'commit')
        g.root = root
        (root / 'vendor').symlink_to(batch.ROOT / 'vendor')
        (root / 'compiler/cmd/kova_format').mkdir(parents=True)
        focused = root / 'compiler/src/parser/format.test.kova'
        focused.parent.mkdir(parents=True)
        focused.write_text('test "second" {}')
        (root / 'compiler/src/a.test.kova').write_text('test "first" {}')
        source = root / 'compiler/main.kova'
        source.write_text('original')
        reference = root / 'reference/bin/kova'
        executable(reference, 'reference', 1)
        g.env.update(KOVA_SELFHOST_RUNTIME_BIN=str(root / 'native/bin'), KOVA_SELFHOST_RUNTIME_ID='runtime',
                     KOVA_SELFHOST_STD_SOURCE='source', KOVA_SELFHOST_STD_PREFIX='prefix', FAULT=fault)
        self.facts_inputs(g, fault)
        candidate = g.candidate
        candidate.parent.mkdir(parents=True)
        candidate.write_text('''#!/bin/sh
set -eu
if [ "$1" = --version ]; then echo compiler; exit; fi
if [ -n "${KOVA_INTERNAL_FACTS_CENSUS:-}" ]; then
    case "$0" in */candidate/bin/kova) ;; *) exit 2 ;; esac
    case "$1:$3" in check:*/dev_facts_cleanup_agreement/main.kova|build:*/dev_facts_task_list/main.kova) ;; *) exit 2 ;; esac
    [ "$2" = --no-cache ]
    if [ "$1" = build ]; then [ "${KOVA_INTERNAL_NO_STD_PACK:-}" = 1 ]; fi
    if [ "$FAULT" = facts-refuse ]; then exit 3; fi
    if [ "$FAULT:$1" = facts-missing:build ]; then exit 0; fi
    cp "$3" "$KOVA_INTERNAL_FACTS_CENSUS/report.json"
    if [ "$FAULT" = facts-extra ]; then cp "$3" "$KOVA_INTERNAL_FACTS_CENSUS/extra.json"; fi
    if [ "$FAULT" = facts-malformed ]; then echo '{' > "$KOVA_INTERNAL_FACTS_CENSUS/report.json"; fi
    exit 0
fi
if [ "$1" = test ]; then
    if [ "$2" = --list ]; then
        echo "package kova_selfhost at $3" >&2
        if [ "$FAULT" != dropped ]; then echo 'src/a.test.kova: first'; fi
        echo 'src/parser/format.test.kova: second'
        exit 0
    fi
    [ "$2" = --no-cache ]
    if [ "$3" = --release ]; then
        case "$4" in
            */compiler/src/a.test.kova)
                echo 'pass  src/a.test.kova "first"'
                echo "1 of 1 tests ($4): 1 passed"
                exit 0 ;;
            */compiler/src/parser/format.test.kova) ;;
            *) exit 2 ;;
        esac
        if [ "$FAULT" = release-rewrite ]; then echo changed > "$4"; fi
        if [ "$FAULT" != release-missing ]; then echo 'pass  src/parser/format.test.kova "second"'; fi
        echo "1 of 1 tests ($4): 1 passed"
        exit 0
    fi
    if [ "$FAULT" != dropped ]; then echo 'pass  src/a.test.kova "first"'; fi
    case "$FAULT" in
        duplicate) echo 'pass  src/a.test.kova "first"' ;;
        cached) echo 'cached  src/parser/format.test.kova "second"' ;;
        *) echo 'pass  src/parser/format.test.kova "second"' ;;
    esac
    if [ "$FAULT" = dropped ]; then echo '1 test: 1 passed, 0 failed'; exit 0; fi
    if [ "$FAULT" = conflicting-summary ]; then echo '2 tests: 1 passed, 1 failed'; fi
    if [ "$FAULT" != truncated ]; then echo '2 tests: 2 passed, 0 failed'; fi
    exit 0
fi
[ "$1" = build ] && [ "$2" = --no-cache ]
out=${3#--out-dir=}
case "$out" in
    */build)
        if [ "$FAULT" = rewrite ]; then echo changed > "$4/main.kova"; fi
        if [ "$FAULT" = missing ]; then exit 0; fi
        cp "$0" "$out/kova" ;;
    */rebuild)
        case "$0" in */build/kova) ;; *) exit 2 ;; esac
        if [ "$FAULT" = touch ]; then
            src="$4/../../main.kova"
            cp -p "$src" "$out/stamp"
            printf modified > "$src"
            touch -r "$out/stamp" "$src"
        fi
        if [ "$FAULT" = mismatch ]; then echo different > "$out/kova_format"; fi ;;
esac
echo formatter >> "$out/kova_format"
chmod +x "$out/kova_format"
if [ "$FAULT" = empty ]; then : > "$out/kova_format"; fi
''')
        candidate.chmod(0o755)
        smoke = root / 'tools/selfhost/formatter_smoke.py'
        smoke.parent.mkdir(parents=True)
        case = root / 'tests/cases/subject/example'
        case.mkdir(parents=True)
        (case / 'expected.txt').touch()
        smoke.with_name('cases-ratchet.tsv').write_text(''.join(
            f'subject/example\tcheck\tprobe\t{i + 1}\n' for i in range(601 if fault == 'floor' else 602)))
        smoke.with_name('command_io.py').write_text('''
import os, sys
assert sys.argv[1].endswith('/candidate/bin/kova')
print('command I/O: 7 passed' if os.environ['FAULT'] == 'io-short' else 'command I/O: 8 passed')
''')
        smoke.with_name('cases_runner.py').write_text("""
import os, sys
from pathlib import Path
args = sys.argv[1:]
assert args.pop(0).endswith('/compiler-package/build/kova')
assert args.pop(0) == '--qualify=baseline-python'
assert args[:3] == ['--candidate-commands=check', '--ratchet', '--no-crash']
assert args[-2] == '--output' and args[-1].endswith('/commands.md')
with Path(args[-1]).with_suffix('.tsv').open('w') as report:
    print('sidecars', 'case', 'command', 'fixture', 'occurrence', 'verdict', 'stream', 'detail', 'streams_equal',
          sep='\\t', file=report)
    for i in range(602):
        print('absent', 'subject/example', 'check', 'probe', i+1, 'equal', '', '', True, sep='\\t', file=report)
assert os.getenv('KOVA_SELFHOST_STD_SOURCE') == 'source' and os.getenv('KOVA_SELFHOST_STD_PREFIX') == 'prefix'
assert 'KOVA_SELFHOST_RUNTIME_BIN' not in os.environ and os.environ['KOVA_SELFHOST_RUNTIME_ID'] == 'runtime'
fault = os.environ['FAULT']
keys = 601 if fault in ('floor', 'short') else 602
print(f'command ratchet: {keys} keys, 0 failures')
if fault == 'skip':
    print('skip example: missing prerequisite')
    print('check inventory: 1 cases, 1 skipped, 2 actions')
elif fault != 'inventory':
    print('check inventory: 1 cases, 0 skipped, 2 actions')
print('check no-crash: 2 actions, 0 failures')
if fault == 'crash':
    print('FAIL example: check crashed')
    sys.exit(1)
""")
        smoke.write_text('import os, sys\n'
                         'assert sys.argv[1::2] == ["--formatter", "--scratch"]\n'
                         'assert sys.argv[2].endswith("/compiler-package/build/kova_format")\n'
                         'if os.environ["FAULT"] == "extra-skip":\n'
                         '    print("front-end: 13 compared, 0 different, 0 unmatched, 5 skipped")\n'
                         'elif os.environ["FAULT"] != "silent":\n'
                         '    print("front-end: 14 compared, 0 different, 0 unmatched, 4 skipped")\n'
                         'if os.environ["FAULT"] == "conflict": print("front-end: 1 different")\n')
        for name, spec in [('one', ''), ('two', ''), ('elsewhere', 'host = "other"')]:
            declaration = root / 'compiler/tests' / name / 'receipt.toml'
            declaration.parent.mkdir(parents=True)
            declaration.write_text(spec)
        smoke.with_name('receipts.py').write_text(r'''
import os, sys
from pathlib import Path
assert sys.argv[1].endswith('/candidate/bin/kova') and '--build-only' in sys.argv
assert os.environ['KOVA_SELFHOST_RUNTIME_BIN'].endswith('/native/bin')
assert sys.argv[sys.argv.index('--builder') + 1].endswith('/candidate/bin/kova')
assert os.environ['KOVA_SLICE_TRACE_LINES'] == '0'
fault = os.environ['FAULT']
if fault != 'no-report':
    Path(sys.argv[sys.argv.index('--completed') + 1]).write_text('one\none\n' if fault == 'repeat' else 'one\ntwo\n')
''')
        with (patch.object(batch.target_cases(), 'DELEGATED', []), redirect_stdout(io.StringIO()),
              patch.object(batch, 'UNIT_TEST_FILES', ('src/a.test.kova', 'src/parser/format.test.kova'))):
            ok = batch.compiler_package(g, reference if fault == 'wrong-compiler' else candidate)
        self.assertEqual(source.read_text(), 'original')
        self.assertEqual(ok, not fault)
        g.verify_compilers()
        return g

    def test_facts_require_both_complete_inventories(self):
        for fault in ('facts-refuse', 'facts-input', 'facts-missing', 'facts-extra', 'facts-malformed', 'facts-type',
                      'facts-duplicate', 'facts-empty', 'facts-profile', 'facts-mismatch', 'omit-specialization'):
            with self.subTest(fault=fault):
                state, errors = self.exercise(fault).verdicts['compiler-package']
                self.assertEqual(state, 'FAIL')
                self.assertIn('exit 3' if fault == 'facts-refuse' else 'invalid facts census', ' '.join(errors))

    def test_missing_or_substituted_results_fail_even_with_zero_exit(self):
        for fault, message in [('duplicate', 'second'), ('cached', 'cached'), ('truncated', 'test summary'),
                               ('conflicting-summary', 'test summary'),
                               ('dropped', 'first'), ('release-rewrite', 'rewrites'), ('release-missing', 'second'),
                               ('repeat', 'two'), ('no-report', 'receipt drivers')]:
            with self.subTest(fault=fault):
                state, errors = self.exercise(fault).verdicts['compiler-package']
                self.assertEqual(state, 'FAIL')
                self.assertIn(message, ' '.join(errors))

    def test_bad_build_or_missing_smoke_receipt_fails_the_lane(self):
        for fault, message in [('wrong-compiler', 'requires the candidate'), ('missing', 'invalid product'), ('empty', 'invalid product'),
                               ('rewrite', 'rewrites'), ('mismatch', 'formatter builds differ'),
                               ('touch', 'rewrites'), ('silent', 'got 0'), ('conflict', 'got 2'),
                               ('extra-skip', '14 compared'), ('floor', 'at least 602'), ('short', 'command ratchet:'), ('io-short', 'command I/O:'),
                               ('inventory', 'check inventory:'), ('skip', 'check inventory:'), ('crash', 'exit 1')]:
            with self.subTest(fault=fault):
                state, errors = self.exercise(fault).verdicts['compiler-package']
                self.assertEqual(state, 'FAIL')
                self.assertIn(message, ' '.join(errors))

    def test_passing_artifact_identifies_the_builders_and_keeps_both_formatters(self):
        from workflow import keep
        self.assertIn('src/abi/arm_encode.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/abi/arm_immediate.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/abi/placement.test.kova', batch.UNIT_TEST_FILES)
        for unit in ('failure_words', 'fixes', 'io_reach', 'link/elf_layout', 'mir/allocate', 'mir/block_order',
                     'mir/build_record', 'mir/emit', 'mir/frame', 'mir/liveness', 'mir/select'):
            self.assertIn(f'src/{unit}.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/abi/relocation.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/abi/relocation_vectors.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/abi/x86_encode.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/c_build/compile.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/c_build/macos_sdk.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/c_build/object_cache.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/c_build/std_objects.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/host/io_failure.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/host/launch.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/host/run.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/hosted/launch.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/hosted/pages.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/hosted/runtime.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/image/vectors.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/image/wire.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/iterator_captures.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/link/link.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/link/load.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/link/object_symbols.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/native_backend.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/native_release.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/apply.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/ast/ast.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/doc/doc.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/doc_api.test.kova', batch.UNIT_TEST_FILES)
        for unit in ('build_outputs', 'c_build/link_failure', 'c_objects', 'diag/diag', 'doc/doc',
                     'doc_command', 'format_probe', 'host/c_tools', 'host/io_failure', 'link/elf_keep',
                     'native_report', 'output_products', 'package_io', 'test_cache', 'test_command'):
            self.assertIn(f'src/{unit}.test.kova', batch.UNIT_TEST_FILES)
        for unit in ('c_build/namespace', 'c_table/wire', 'diff', 'host/temp', 'parser/std_index',
                     'seam/native_replay', 'std_assets/assets', 'store/body'):
            self.assertIn(f'src/{unit}.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/parser/format.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/store/blake3.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/system_cc.test.kova', batch.UNIT_TEST_FILES)
        self.assertIn('src/target/target.test.kova', batch.UNIT_TEST_FILES)
        g = self.exercise('')
        lane = 'compiler-package'
        self.assertEqual([line.split()[1] for line in g.compilers[lane]], ['candidate', 'package'])
        g.report()
        artifact = g.directory / 'report'
        self.assertEqual(keep(g.directory, artifact), [])
        products = artifact / g.artifacts.relative_to(g.directory) / lane
        report = (artifact / 'REPORT.md').read_text()
        self.assertIn('command ratchet: 602 keys, 0 failures', report)
        self.assertIn('check inventory: 1 cases, 0 skipped, 2 actions', report)
        self.assertNotIn('runner: cases sha256=', report)
        self.assertIn('2 tests: 2 passed, 0 failed', (products / 'tests.log').read_text())
        for label in ('src.a-release', 'src.parser.format-release'):
            self.assertIn('1 of 1 tests', (products / f'{label}.log').read_text())
        self.assertEqual((products / 'completed.txt').read_text().splitlines(), ['one', 'two'])
        facts = [json.loads(line) for line in (products / 'facts.jsonl').read_text().splitlines()]
        self.assertEqual([row['source'] for row in facts], ['tests/cases/memory/dev_facts_cleanup_agreement/main.kova',
                                                           'tests/cases/concurrency/dev_facts_task_list/main.kova'])
        digest = hashlib.sha256(g.candidate.read_bytes()).hexdigest()
        self.assertEqual([row['candidate_sha256'] for row in facts], [digest, digest])
        sums = (products / 'SHA256SUMS').read_text().splitlines()
        self.assertEqual([line.split()[1] for line in sums], ['build/kova', 'build/kova_format', 'rebuild/kova_format'])
        for line in sums:
            digest, name = line.split()
            self.assertEqual(digest, hashlib.sha256((products / name).read_bytes()).hexdigest())


class FastCandidate(FastCheckout):
    def test_refusing_development_compiler_stops_api_without_fallback(self):
        self.write('lib/std/API.txt', 'expected\n')
        bootstrap = self.bootstrap

        def refusing(*args, **kwargs):
            binary, env = bootstrap(*args, **kwargs)
            self.addCleanup(shutil.rmtree, binary.parents[3], ignore_errors=True)
            marker = self.write('kova-out/invoked')
            binary.write_text(f'#!/bin/sh\n[ "$1" = doc ] || exit 0\necho "$@" > "{marker}"\nexit 42\n')
            return binary, env

        with patch.object(batch.routing().verify_switch, 'bootstrap', refusing):
            self.assertIn('api failed', self.fast(status=1))
        self.assertEqual((self.root / 'kova-out/invoked').read_text(), 'doc --list\n')
        self.assertFalse((self.root / '.git/kova-test/fast').exists())

    def test_mismatched_runtime_blocks_dispatch(self):
        self.write('compiler/src/checker/new.kova')
        bootstrap = self.bootstrap

        def mismatched(*args, **kwargs):
            binary, env = bootstrap(*args, **kwargs)
            assets = binary.with_name('kova-runtime')
            assets.unlink()
            assets.mkdir()
            return binary, env

        with patch.object(batch.routing().verify_switch, 'bootstrap', mismatched):
            with self.assertRaisesRegex(ValueError, 'runtime mismatch'):
                self.fast()
        self.assertFalse(self.commands)
