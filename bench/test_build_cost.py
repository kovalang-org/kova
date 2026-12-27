"""Checks for build lane setup, sampling boundaries, and score eligibility."""

from copy import deepcopy
import json
from pathlib import Path
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest.mock import Mock, patch

import build_cost as cost
import build_job
from build_scale import gen
import common
import paired_runs
from test_scoreboard import board


def setUpModule():
    # Timing chunks snapshot host memory from /proc; keep this host's fragmentation out of these checks.
    unittest.enterModuleContext(patch.object(common, 'PROC', Path('/nonexistent')))


class BuildCostTest(unittest.TestCase):
    def test_select_compile_only(self):
        runtime, builds = board.selections(['map', '10k', 'map-main', 'http_tls'], False, False)
        self.assertEqual((runtime, builds), (['map-main'], ['10k', 'http_tls']))
        self.assertEqual(board.selections(['100k'], False, False), ([], ['100k']))
        with self.assertRaisesRegex(ValueError, 'no runtime lane'):
            board.selections(['100k'], True, False)

    def test_scale_cold_edit_reuses_cache_and_changes_one_line(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            row = cost.prepare(root, {'pair': None}, {'10k': (None, None, [], None, None)}, None)['10k']
            self.assertEqual(row['physical_lines'], 10_000)
            spec = row['lanes']['native']
            self.assertEqual(sum(p.read_text().count('\n') for p in Path(spec['source']).rglob('*.kova')), 10_000)
            work = root / 'job'
            conf = dict(kova='/bin/kova')
            cold = cost.plan('native', 'release', 'cold', '10k', spec, conf, work)
            main = work / 'input/10k/src/main.kova'
            before = main.read_text()
            warm = cost.plan('native', 'release', 'edit', '10k', spec, conf, work)
            self.assertEqual(cold, warm)
            self.assertFalse(Path(cold['env']['XDG_CACHE_HOME']).exists())
            self.assertNotIn('HOME', cold['env'])
            self.assertNotIn('KOVA_INTERNAL_IO_SELECT', cold['env'])
            self.assertNotIn('KOVA_CACHE', cold['env'])
            for lane in ('native', 'base'):
                dev = cost.plan(lane, 'dev', 'cold', '10k', spec, dict(conf, pair='/bin/base'), root / lane)
                self.assertEqual(dev['env']['KOVA_CACHE'], '0')
            self.assertEqual(warm['steps'][0]['argv'][:3], ['/bin/kova', 'build', '--release'])
            self.assertEqual(warm['env']['XDG_CACHE_HOME'], str(work / 'cache'))
            self.assertEqual(main.read_text(), before.replace('var score: u64 = 1', 'var score: u64 = 2', 1))
            with self.assertRaisesRegex(ValueError, 'exactly one'):
                cost.plan('native', 'release', 'edit', '10k', spec, conf, work)
            with self.assertRaises(FileExistsError):
                cost.plan('native', 'release', 'cold', '10k', spec, conf, work)

    def test_tls_build_is_named_by_its_manifest(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            src = cost.HERE / 'http_tls/kova'
            row = cost.prepare(root, {'pair': '/bin/base'}, {'http_tls': (src, None, [], None, None)}, None)['http_tls']
            self.assertEqual(list(row['lanes']), ['native', 'base'])
            spec = row['lanes']['base']
            cold = cost.plan('base', 'dev', 'cold', 'http_tls', spec, {'pair': '/bin/base'}, root / 'work')
            self.assertEqual(cold['exe'], str(root / 'work/http_tls'))
            self.assertNotIn('--release', cold['steps'][0]['argv'])
            self.assertEqual(cold['env']['KOVA_INTERNAL_IO_SELECT'], 'auto')

    def test_clang_edit_replays_only_from_app_tu(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            source = root / 'bundle'
            source.mkdir()
            (source / 'main.c').write_text('int main(void) { return 0; }\n')
            frozen = root / 'frozen'
            steps = [dict(cwd='.', tool='cc', argv=[f'-{name}'], output=name)
                     for name in ('std.o', 'main.o', 'program')]
            steps.append(dict(rename=['program', 'run/app']))
            variant = dict(root=str(frozen), steps=steps, tools={'cc': '/usr/bin/clang'})
            spec = dict(source=str(source), binary='run/app', variant=variant, edit_from=1,
                        edit=('main.c', None, 'int kova_scoreboard_edit_marker = 1;'))
            work = root / 'work'
            saved = work / 'input/app/tmp/score-build-plan.json'
            cold = cost.plan('clang', 'release', 'cold', 'app', spec, {}, work)
            self.assertEqual(json.loads(saved.read_text())['steps'], cold['steps'])
            self.assertEqual(cold['steps'], [dict(cwd=str(frozen), argv=['/usr/bin/clang', f'-{name}'])
                                           for name in ('std.o', 'main.o', 'program')]
                             + [dict(rename=[str(frozen / 'program'), str(frozen / 'run/app')])])
            self.assertEqual(cold['sandbox'].count('--unshare-net'), 1)
            warm = cost.plan('clang', 'release', 'edit', 'app', spec, {}, work)
            self.assertEqual(warm['steps'], cold['steps'][1:])
            self.assertTrue((work / 'input/app/main.c').read_text().endswith(spec['edit'][2] + '\n'))
            self.assertNotIn(spec['edit'][2], (source / 'main.c').read_text())

    def test_port_caches_and_profiles(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            source = root / 'source'
            source.mkdir()
            for lane, file, line, cache in [('go', 'main.go', 'const marker = 1', 'GOCACHE'),
                                             ('rust', 'main.rs', 'const MARKER: u32 = 1;', 'CARGO_TARGET_DIR')]:
                (source / file).write_text('\n')
                spec = dict(source=str(source), binary='app', edit=(file, None, line))
                for tier in ('dev', 'release'):
                    work = root / lane / tier
                    cold = cost.plan(lane, tier, 'cold', 'app', spec, {}, work)
                    self.assertFalse(Path(cold['env'][cache]).exists())
                    Path(cold['env'][cache]).mkdir()
                    warm = cost.plan(lane, tier, 'edit', 'app', spec, {}, work)
                    self.assertTrue(Path(warm['env'][cache]).is_dir())
                    self.assertEqual(cold, warm)
                    flag = '--release' if lane == 'rust' else '-gcflags=-N -l'
                    self.assertEqual(flag in cold['steps'][0]['argv'], (tier == 'release') == (lane == 'rust'))

    def test_build_lanes_interleave_pairs_and_skip_failed_cold_edit(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            order = []

            def scope(_script, _raw, jobs, smoke):
                order.append(jobs)
                self.assertTrue(smoke)
                return {'error': 'failed cold'} if jobs[0][:2] == ['base', 'cold'] else {}

            row = {'lanes': {'native': {}, 'base': {}, 'clang': {}}}
            self.assertEqual(cost.lanes(row, 'dev', 1), ['native', 'base'])
            with (patch.object(cost, 'scope', side_effect=scope), patch.object(cost, 'uptime', return_value='load'),
                  patch.object(cost, 'plan', side_effect=lambda lane, tier, cache, name, spec, conf, work:
                               [lane, cache, work.name])):
                samples = cost.measure([], root, {'smoke': True}, row, 'app', 'release', 4, 1)['samples']
            self.assertEqual(order, [[[lane, cache, str(i)] for i in range(4)] for lane, cache in
                                     [('base', 'cold'), ('native', 'cold'), ('native', 'edit')]])
            self.assertEqual([(s['lane'], s['cache']) for s in samples],
                             [('base', 'cold'), ('native', 'cold'), ('native', 'edit')])

    def test_wait4_accounts_for_all_graph_commands(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            exe = root / 'program'
            proc = Mock(pid=99)
            usage = [SimpleNamespace(ru_utime=.002, ru_stime=.001, ru_maxrss=60),
                     SimpleNamespace(ru_utime=.003, ru_stime=.004, ru_maxrss=40)]
            def start(*args, **kwargs):
                exe.touch(mode=0o755)
                return proc

            with (patch.object(build_job.sp, 'Popen', side_effect=start),
                  patch.object(build_job.os, 'wait4', side_effect=[(99, 0, u) for u in usage]),
                  patch.object(build_job.time, 'monotonic_ns', side_effect=[30, 40])):
                info = dict(steps=[{'argv': ['compile']}, {'argv': ['link']}], cwd=folder, env={}, exe=str(exe))
                obs = build_job.job(info, root / 'build.log', False)
            self.assertEqual(obs, dict(user_us=5000, sys_us=5000, cpu_us=10_000, max_rss_kib=60, wall_ns=10))

    def test_wait4_includes_the_waited_grandchild(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            exe = root / 'program'
            child = ('import time\n'
                     'data = bytearray(64 * 1024 * 1024)\n'
                     'end = time.process_time() + .020\n'
                     'while time.process_time() < end: pass\n')
            # The direct process waits and execs a tiny writer; the grandchild
            # accounts for nearly all of the CPU and the high-water RSS.
            step = ['/bin/sh', '-c', '"$1" -c "$2" && exec /usr/bin/install /bin/true "$3"',
                    'sh', sys.executable, child, str(exe)]
            obs = build_job.job(dict(steps=[dict(argv=step)], cwd=folder, env={}, exe=str(exe)),
                                root / 'build.log', False)
            self.assertGreaterEqual(obs['cpu_us'], 20_000)
            self.assertGreaterEqual(obs['max_rss_kib'], 64 * 1024)

    def test_stale_executable_cannot_pass_edit(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            exe = root / 'program'
            exe.touch(mode=0o755)
            info = dict(steps=[dict(argv=['/bin/true'])], cwd=folder, env={}, exe=str(exe))
            self.assertIn('did not refresh', build_job.job(info, root / 'edit.log', True)['error'])

    def test_failed_build_names_its_command_and_output_tail(self):
        with TemporaryDirectory() as folder:
            root = Path(folder)
            kova = root / 'kova'
            # A stale package fails at its first error; the build's last lines name it.
            kova.write_text('#!/bin/sh\nfor i in $(seq 30); do echo "note $i"; done\n'
                            'echo "error: unknown type void" >&2\necho "1 error" >&2\nexit 1\n')
            kova.chmod(0o755)
            (root / 'pkg').mkdir()
            argv = [str(kova), 'build', '--release', 'pkg']
            info = dict(steps=[dict(argv=argv)], cwd=folder, env={}, exe=str(root / 'scale'))
            error = build_job.job(info, root / 'build.log', False)['error']
            self.assertTrue(error.startswith(f'`{kova} build --release pkg` exited 1; see {root / "build.log"}\n'), error)
            self.assertTrue(error.endswith('error: unknown type void\n    1 error'), error)
            self.assertEqual(len(error.splitlines()), 1 + build_job.TAIL_LINES)
            self.assertNotIn('note 18\n', error)
            with self.assertRaisesRegex(cost.sp.SubprocessError, r'(?s)exited 1; see .*compile\.log\n.*1 error$'):
                cost.inputs.logged(argv, root / 'compile.log', cwd=folder)
            with self.assertRaisesRegex(ValueError, r'(?s)`\S+ build --release \S+/input` exited 1;.*1 error$'):
                paired_runs.compile_copy(root / 'copy', str(kova), root / 'pkg', env={}, release=True)
            # The Kova via C replay's worker: its build printed to the job's log, from inside the sandbox.
            worker = ['sh', '-c', 'echo "error: no such file" >&2; echo \'{"error": "`clang` exited 1"}\'']
            error = cost.run_job(dict(sandbox=worker, cwd=folder, env={}), root / 'clang.log', False)['error']
            self.assertEqual(error, f'`clang` exited 1; see {root / "clang.log"}\n    error: no such file')
            error = cost.run_job(dict(sandbox=['sh', '-c', 'echo crashed >&2; exit 3'], cwd=folder, env={}),
                                 root / 'clang.log', False)['error']
            self.assertEqual(error, f'frozen build worker exited 3; see {root / "clang.log"}\n    crashed')

    def test_build_round_errors_reach_the_console(self):
        r = dict(samples=[dict(lane='native', cache='cold', error='1/1 builds failed: `kova build` exited 1')],
                 compile={'native': {'error': 'perf exited 1'}})
        self.assertEqual(cost.errors(r), ['native cold: 1/1 builds failed: `kova build` exited 1',
                                          'native compile instructions: perf exited 1'])
        self.assertEqual(cost.errors(dict(r, error='round 0: measure exited 1'))[0], 'round 0: measure exited 1')

    def test_generator_replaces_a_stale_package_and_keeps_a_current_one(self):
        with TemporaryDirectory() as folder:
            out = Path(folder) / 's10000'
            self.assertTrue(gen.refresh(out, 10_000, 964).endswith('written'))
            self.assertTrue(gen.refresh(out, 10_000, 964).endswith('up to date'))
            # A build's outputs are not the package's sources.
            (out / 'kova-out/development').mkdir(parents=True)
            (out / 'kova-out/development/scale').write_bytes(b'\x7fELF')
            self.assertTrue(gen.refresh(out, 10_000, 964).endswith('up to date'))
            main = out / 'src/main.kova'
            main.write_text(main.read_text().replace(') !std::IoError', ') void!std::IoError'))
            (out / 'src/scale').write_bytes(b'\x7fELF\xff')
            self.assertTrue(gen.refresh(out, 10_000, 964).endswith('(src/main.kova and 1 more differed); regenerated'))
            self.assertFalse((out / 'src/scale').exists())
            self.assertIn(') !std::IoError', main.read_text())
            other = Path(folder) / 'other'
            (other / 'src').mkdir(parents=True)
            with self.assertRaisesRegex(ValueError, 'not a generated build_scale package'):
                gen.refresh(other, 10_000, 964)
            self.assertTrue((other / 'src').is_dir())

    def test_report_ratios_verdict_scale_and_previous(self):
        def series(**cpu):
            return [dict(samples=[dict(lane=lane, cache=cache, round=0, cpu_us=v, peak_kib=v * 1024,
                                       max_rss_kib=v * 128, wall_ns=v * 1000)
                                  for lane, times in cpu.items()
                                  for cache, v in zip(('cold', 'edit'), times, strict=True)])]

        results = {n: {'release': {'1': series(native=(cpu, cpu))}}
                   for n, cpu in zip(cost.SIZES, (20, 40, 100), strict=True)}
        results['map'] = {'release': {'1': series(native=(600, 450), clang=(4000, 3000))}}
        rows = {n: dict(lanes={'native': {'hashes': {}, 'edit': ['m', 'a', 'b']}}, actions=[], errors={}, excluded={})
                for n in results}
        rows['map']['lanes']['clang'] = deepcopy(rows['map']['lanes']['native'])
        for n in cost.SIZES:
            rows[n]['physical_lines'] = cost.SIZES[n]
        data = dict(mode='quiet', config=dict(smoke=False, build_reps=1), build_method={}, build_results=results,
                    prepare=dict(tools={}, build_rows=rows))
        past = deepcopy(data)
        past['prepare']['tools']['cpu'] = 'Model: X\nBogoMIPS: 4800.00'
        data['prepare']['tools']['cpu'] = 'Model: X\nBogoMIPS: 4800.01'
        past['build_results']['map']['release']['1'][0]['samples'][0]['cpu_us'] = 750
        tables, notes = cost.report(data, past)
        self.assertIn('0.150×', tables['map'][1])
        rows['map']['source_changed'] = 'source changed since capture: main.kova (why)'
        labelled, labelled_notes = cost.report(data, past)
        self.assertEqual(labelled['map'][:2], ['### map build', rows['map']['source_changed']])
        self.assertIn('| map (source edited after its Kova via C capture) | cold | 0.150× | pass |', '\n'.join(labelled_notes))
        del rows['map']['source_changed']
        summary = '\n'.join(notes)
        self.assertIn('| Workload | Cache | Kova / Kova via C CPU | Verdict (≤ 15%) |', summary)
        self.assertIn('| map | cold | 0.150× | pass |', summary)
        self.assertIn('| map | edit | 0.150× | pass |', summary)
        self.assertIn('| cold | 5.000× | 2.500× | pass |', summary)
        self.assertIn('| map | native | release | cold | 1 | -20.00% | +0.00% | +0.00% | +0.00% |', summary)
        # The edit exceeds the cap by 1 µs but still displays as 0.150×.
        results['map']['release']['1'][0]['samples'][1]['cpu_us'] = 451
        results['100k']['release']['1'][0]['samples'][1]['cpu_us'] = 150
        summary = '\n'.join(cost.report(data, {})[1])
        self.assertIn('| map | edit | 0.150× | over budget |', summary)
        self.assertIn('| edit | 7.500× | 3.750× | above linear |', summary)
        past['prepare']['build_rows']['map']['lanes']['native']['edit'] = ['m', 'a', 'c']
        self.assertIn('not comparable', '\n'.join(cost.report(data, past)[1]))
        self.assertEqual(cost.selected_samples(results['map']['release']['1'], 'native', 'cold', 2), [])
        results['map']['release']['1'][0]['samples'][2]['error'] = 'failed'
        self.assertIn('| map | cold | — | not measured |', '\n'.join(cost.report(data, {})[1]))


if __name__ == '__main__':
    unittest.main()
