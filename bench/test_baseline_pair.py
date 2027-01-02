"""Baseline pairing: allowed source drift, verdicts and independent counter observations."""
from contextlib import redirect_stdout
import io
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import baseline_pair as bp
import common
from common import counts


LOAD = 'load average: 4.0, 3.0, 2.0'


def setUpModule():
    # Timing chunks snapshot host memory from /proc; keep this host's fragmentation out of these checks.
    unittest.enterModuleContext(patch.object(common, 'PROC', Path('/nonexistent')))
    # The shared host's timing tool, wherever the tests run.
    unittest.enterModuleContext(patch.object(bp, 'SHARED_HOST', True))


def config(counter_runs=1):
    lanes = {lane: dict(rev=bp.BASE_REV, mode='release', builder='seed ' + '5e' * 32, kova=f'/kova/{lane}/bin/kova')
             for lane in bp.LANES}
    return dict(lanes=lanes, pairs=3, quiet=False, date='today', counter_runs=counter_runs)


def perf_output(argv, n):
    Path(argv[argv.index('-o') + 1]).write_text(f'{n};;instructions:u;500;100.00\n'
                                              '34;;cycles:u;500;100.00\n0;;branch-misses:u;500;100.00\n'
                                              '3;;cache-misses;500;100.00\n')


class BaselinePairTest(unittest.TestCase):
    def test_bad_candidate_stamp_stops_setup_with_install_recipe(self):
        valid = f'{bp.BASE_REV}\nrelease\nseed {"5e" * 32}\n'.encode()
        cases = {
            'missing': None,
            'empty': b'',
            'one field': bp.BASE_REV.encode(),
            'one line': valid.replace(b'\n', b' '),
            'extra field': valid + b'extra\n',
            'blank field': valid.replace(b'release', b''),
            'wrong mode': valid.replace(b'release', b'ReleaseFast'),
            'non-hex': valid.replace(bp.BASE_REV.encode(), b'main'),
            'trailing whitespace': valid.replace(b'5e\n', b'5e \t\n'),
            'CRLF': valid.replace(b'\n', b'\r\n'),
            'bad seed': valid.replace(b'seed 5e', b'seed '),
            'non-text': b'\xff',
        }
        with TemporaryDirectory() as folder, patch.object(bp, 'capture', return_value=bp.BASE_REV):
            root = Path(folder)
            base, new, out = (root / n for n in ('base', 'new install', 'result'))
            for prefix in (base, new):
                (prefix / 'bin').mkdir(parents=True)
                (prefix / 'bin/kova').touch()
            (base / 'REVISION').write_bytes(valid)
            argv = [bp.SCRIPT[-1], str(out), '--base', str(base), '--new', str(new), '--smoke', '--only', 'raytrace']
            for label, text in cases.items():
                stamp = new / 'REVISION'
                if text is not None:
                    stamp.write_bytes(text)
                err = io.StringIO()
                with (self.subTest(label=label), patch.object(bp.sys, 'argv', argv), patch.object(bp.sys, 'stderr', err),
                      patch.object(bp.sp, 'run', side_effect=AssertionError('setup must not start preparation'))):
                    with self.assertRaises(SystemExit) as exit_:
                        bp.main()
                    self.assertEqual(exit_.exception.code, 2)
                    self.assertIn(str(stamp), err.getvalue())
                    self.assertIn('tools/kova_at.py ', err.getvalue())
                    self.assertNotIn('Traceback', err.getvalue())
                    self.assertFalse(out.exists())

    def test_valid_compiler_stamps_preserve_metadata(self):
        with TemporaryDirectory() as folder:
            prefix = Path(folder)
            (prefix / 'bin').mkdir()
            kova = prefix / 'bin/kova'
            kova.write_bytes(b'compiler')
            for rev, expected, mode, builder, ending in (
                    (bp.BASE_REV, bp.BASE_REV, 'release', 'seed ' + '5e' * 32, '\n'),
                    (bp.BASE_REV, bp.BASE_REV, 'ReleaseFast', 'zig 0.17.1', '\n'),
                    (bp.BASE_REV[:9], None, 'ReleaseFast', 'zig 0.17.1-dev.42+deadbeef', '')):
                with self.subTest(rev=rev, mode=mode):
                    (prefix / 'REVISION').write_text(f'{rev}\n{mode}\n{builder}{ending}')
                    self.assertEqual(bp.install(prefix, expected), dict(kova=str(kova), rev=rev, mode=mode,
                                                                        builder=builder, sha256=bp.inputs.digest(kova)))

    def test_only_known_spelling_may_differ(self):
        with TemporaryDirectory() as folder:
            base, new = Path(folder, 'base'), Path(folder, 'new')
            for root, text in ((base, 'fn f() void!E {}\nfn g() (?Value)!Fault {}\n'
                                      'let a = String.' 'from_bytes(own xs)\nlet b = String.' 'view(ys)\nlet c = s.bytes()[i]\nlet d = s.bytes().get(i)\n'),
                               (new, 'fn f() !E {}\nfn g() ?Value!Fault {}\n'
                                     'let a = String.from(own xs)\nlet b = String.over(ys)\n'
                                     'let c = s[i]\nlet d = s.get(i)\n')):
                (root / 'src').mkdir(parents=True)
                (root / 'src/main.kova').write_text(text)
            self.assertEqual(bp.spelling_diff(base, new), [])
            self.assertEqual(bp.spelling_diff(base, base), [])
            (new / 'src/main.kova').write_text('fn f() !E {}\nfn g() ?Value!Fault { return }\n')
            (new / 'extra.kova').write_text('')
            self.assertEqual(bp.spelling_diff(base, new), ['extra.kova', 'src/main.kova'])

    def test_spelled_out_std_names(self):
        # Split so that the replace that renamed them leaves the old names here.
        old = 'testing::expect_' 'eq(f(a), b)\nascii::eq_' 'ignore_case(a, b) unicode::' 'fold(s) xs.fold(s)'
        new = 'testing::expect(f(a) == b)\nascii::equal_ignore_case(a, b) unicode::case_fold(s) xs.fold(s)'
        self.assertEqual(bp.respell(old), bp.respell(new))

    def test_sort_callback_spelling_does_not_match_natural_sort(self):
        self.assertEqual(bp.respell('xs->sort(less)'), bp.respell('xs->sort_by(less)'))
        self.assertEqual(bp.respell('xs->sort()'), 'xs->sort()')

    def test_byte_slice_spelling_is_not_an_index(self):
        self.assertEqual(bp.respell('s.bytes()[a..<b]'), 's.bytes()[a..<b]')

    def test_verdict_marks_rows_near_the_line(self):
        self.assertEqual([bp.verdict(d) for d in (-.1, .029, .03, .06, .071)], ['ok', 'ok', 'ok, close', 'over, close', 'over'])

    def test_package_name_selects_its_runtime_and_build_rows(self):
        rows, builds = bp.selection(['sort', '100k', 'http_tls', 'loc'])
        self.assertEqual(rows, ['sort-main', 'loc/5000', 'loc/zig-std', 'loc/zig-lib', 'build_scale/100k'])
        self.assertEqual(builds, ['100k', 'sort', 'loc', 'http_tls'])
        self.assertIn('loc/200000', bp.selection(['loc/200000'])[0])
        for name in ('raytrace', 'nbody', 'spectralnorm', 'mandelbrot'):
            self.assertEqual(bp.selection([name]), ([f'{name}-main'], [name]))
        with self.assertRaises(ValueError):
            bp.selection(['nope'])

    def test_frontend_is_one_runtime_row_and_one_build_package(self):
        self.assertEqual(bp.selection(['frontend']), (['frontend'], ['frontend']))
        runtime, builds = bp.selection(None)
        self.assertEqual(runtime.count('frontend'), 1)
        self.assertEqual(builds.count('frontend'), 1)
        # A clone of the published history lacks the default base commit, which is older: git can't answer here.
        with patch.object(bp, 'predates', return_value=True) as predates:
            skipped, runtime, builds = bp.unpaired(dict(config(), rows=['frontend'], builds=['frontend']))
        predates.assert_called_once_with(bp.BASE_REV, bp.NEEDS['frontend'][0])
        self.assertEqual((list(skipped), runtime, builds), (['frontend'], [], []))

    def test_byte_hash_pairs_both_modes_without_frozen_inputs(self):
        rows = ['byte_hash/order', 'byte_hash/shifts']
        self.assertEqual(bp.selection(['byte_hash']), (rows, ['byte_hash']))
        self.assertTrue(set(rows) <= set(bp.selection(None)[0]))
        conf = dict(config(), rows=rows, builds=['byte_hash'])
        with patch.object(bp, 'predates', return_value=True):
            skipped, runtime, builds = bp.unpaired(conf)
        self.assertEqual((list(skipped), runtime, builds), (['byte_hash'], [], []))
        with (patch.object(bp.inputs, 'open_frozen') as frozen,
              patch.object(bp.inputs, 'build_launcher', return_value={'exe': 'launcher'})):
            actions, _ = bp.paired_runs.plan_actions(None, rows)
        frozen.assert_not_called()
        for key in rows:
            self.assertEqual(actions[key], dict(action=bp.inputs.action(None, None, key), seed={}))

    def test_standalone_workloads_unpaired_when_base_predates_required_features(self):
        for name, modes in (('string_keys', ('count', 'sort')), ('output_volume', ('lines', 'fasta', 'print')),
                            ('shortest_paths', ('hand', 'std')), ('ownership_churn', ('nested', 'records')),
                            ('alignment', ('trace', 'score')),
                            ('concurrency', ('pingpong', 'spawn', 'mapreduce', 'lock')),
                            ('wide_ints', ('pidigits', 'mulhash')),
                            ('unicode_text', ('fold', 'graphemes', 'width')),
                            ('math_fns', ('blackscholes', 'softmax', 'trig'))):
            with self.subTest(name=name):
                rows = [f'{name}/{mode}' for mode in modes]
                self.assertEqual(bp.selection([name]), (rows, [name]))
                conf = dict(config(), rows=rows, builds=[name])
                with patch.object(bp, 'predates', return_value=True):
                    skipped, runtime, builds = bp.unpaired(conf)
                self.assertEqual((list(skipped), runtime, builds), ([name], [], []))

    def test_startup_rows_unpaired_when_base_predates_required_features(self):
        rows = ['startup/hello', 'startup/cli']
        names = ['startup_hello', 'startup_cli']
        self.assertEqual(bp.selection(['startup']), (rows, []))
        with patch.object(bp, 'predates', return_value=True):
            skipped, runtime, builds = bp.unpaired(dict(config(), rows=rows, builds=names))
        self.assertEqual((list(skipped), runtime, builds), (names, [], []))

    def test_release_cpu_weights_each_program_once_and_excludes_build_scale(self):
        with TemporaryDirectory() as folder, redirect_stdout(io.StringIO()):
            out = Path(folder)
            (out / 'groups').mkdir()
            rows = {'byte_hash/order': 100, 'byte_hash/shifts': 625, 'sort-main': 100,
                    'frontend': 320, 'build_scale/10k': 900}
            bp.save(out / 'config.json', config(counter_runs=0))
            bp.save(out / 'plan.json', dict(builds={}, errors={}, runtime={k: dict(exes=bp.TIERS) for k in rows}))
            for key, cpu in rows.items():
                for tier in bp.TIERS:
                    base = dict(cpu_us=100, rss_kib=1)
                    new = dict(base, cpu_us=cpu if tier == 'release' else 200)
                    bp.save(bp.group_path(out, f'run/{tier}/{key}'),
                            dict(samples=[[base, new]] * 3, load_start=LOAD, load_end=LOAD))
            self.assertEqual(bp.report(out), 0)
            report = (out / 'REPORT.md').read_text()
            self.assertIn('Release runtime CPU: **+100.00%** (scoreboard programs: 3)', report)
            self.assertEqual(report.count('| runtime CPU | release | — | frontend |'), 1)

    def test_standalone_rows_use_compatible_source_and_explicit_oracles(self):
        names = ['raytrace', 'nbody', 'spectralnorm', 'mandelbrot']
        source_paths = {f'bench/{name}/kova' for name in names}
        nbody_file, nbody_anchor, _ = bp.build_cost.KOVA_EDITS['nbody']
        rewrites = {
            'nbody': (nbody_file, f'{nbody_anchor}\n'),
            'raytrace': ('src/vec.kova', 'struct Vec3 { x: f64, y: f64, z: f64 }\n'),
        }
        pinned = {
            '016c0fc1390e46584fa295126315b71edaa46a30': 'nbody',
            'fbcd8d9c44d207ec99e0e578240abf5b8ccff31b': 'raytrace',
        }

        def archive(dest, rev, paths):
            dest.mkdir(parents=True, exist_ok=True)
            archived = source_paths.intersection(paths)
            if rev == 'candidate':
                self.assertEqual(archived, source_paths)
            elif rev == bp.BASE_REV:
                self.assertEqual(archived, set())
            else:
                self.assertEqual(archived, {f'bench/{pinned[rev]}/kova'})
            for path in archived:
                bp.build_cost.stage(bp.ROOT / path, dest / path, ('**/*.kova', 'kova.toml'))
                if rev in pinned:
                    file, text = rewrites[pinned[rev]]
                    (dest / path / file).write_text(text)

        conf = dict(config(), rows=[f'{name}-main' for name in names], builds=names)
        conf['lanes']['new']['rev'] = 'candidate'
        with (TemporaryDirectory() as folder, redirect_stdout(io.StringIO()),
              patch.object(bp, 'archive', side_effect=archive), patch.object(bp, 'generator'),
              patch.object(bp, 'present', return_value=set()),
              patch.object(bp.inputs, 'build_launcher', return_value={'exe': 'launcher'}),
              patch.object(bp.inputs, 'tools', return_value={}),
              patch.object(bp, 'compile_runtime', return_value='exe') as compile_runtime):
            out = Path(folder)
            plan = bp.prepare(out, conf)
            self.assertEqual(plan['errors'], {})
            for name in names:
                sources = [call.args[2] for call in compile_runtime.call_args_list if call.args[2].parent.name == name]
                base, new = (out / 'src' / lane / 'bench' / name / 'kova' for lane in ('base', 'new'))
                self.assertEqual(sources, [base, base, new, new])
                self.assertEqual(bp.spelling_diff(base, new, name), [])
                self.assertEqual(bp.spelling_diff(base, new), [rewrites[name][0]] if name in rewrites else [])
                build_lanes = plan['builds'][name]['lanes']
                self.assertEqual(build_lanes['base']['hashes'], bp.inputs.file_hashes(base))
                self.assertEqual(build_lanes['native']['hashes'], bp.inputs.file_hashes(new))
                self.assertEqual(plan['runtime'][f'{name}-main']['action'], bp.inputs.action(None, None, f'{name}-main'))

    def test_a_package_the_base_cannot_build_is_left_unpaired(self):
        conf = dict(config(), rows=['sort-main', 'regex_logs-main', 'build_scale/10k'], builds=['10k', 'regex_logs', 'sort'])
        with patch.object(bp, 'predates', return_value=True) as predates:
            skipped, rows, builds = bp.unpaired(conf)
        predates.assert_called_once_with(bp.BASE_REV, bp.NEEDS['regex_logs'][0])
        self.assertEqual(list(skipped), ['regex_logs'])
        self.assertIn('predates std::regex', skipped['regex_logs'])
        self.assertEqual((rows, builds), (['sort-main', 'build_scale/10k'], ['10k', 'sort']))
        with patch.object(bp, 'predates', return_value=False):
            self.assertEqual(bp.unpaired(conf), ({}, conf['rows'], conf['builds']))
        with patch.object(bp, 'predates', side_effect=AssertionError('not selected')):
            self.assertEqual(bp.unpaired(dict(conf, rows=['sort-main'], builds=['sort']))[0], {})
        # A checkout that can't tell (it lacks the commit) stops rather than reading the base as older.
        for code, older in ((0, False), (1, True)):
            with patch.object(bp.sp, 'run', return_value=bp.sp.CompletedProcess([], code)):
                self.assertIs(bp.predates('base', 'since'), older)
        with (patch.object(bp.sp, 'run', return_value=bp.sp.CompletedProcess([], 128)),
              self.assertRaisesRegex(ValueError, 'exit 128')):
            bp.predates('base', 'since')

    def test_base_revision_must_name_a_commit_and_match_the_base_stamp(self):
        other = 'c' * 40
        with TemporaryDirectory() as folder:
            root = Path(folder)
            for lane in bp.LANES:
                (root / lane / 'bin').mkdir(parents=True)
                (root / lane / 'bin/kova').touch()
                (root / lane / 'REVISION').write_text(f'{bp.BASE_REV}\nrelease\nseed {"5e" * 32}\n')
            argv = [bp.SCRIPT[-1], str(root / 'out'), '--base', str(root / 'base'), '--new', str(root / 'new'),
                    '--smoke', '--base-rev']
            for rev, capture, message in (
                    ('nope', bp.sp.CalledProcessError(1, 'git'), '--base-rev nope names no commit'),
                    ('c' * 9, [other], f"names {bp.BASE_REV}, not {other}")):
                err = io.StringIO()
                with (self.subTest(rev=rev), patch.object(bp.sys, 'argv', argv + [rev]),
                      patch.object(bp.sys, 'stderr', err), patch.object(bp, 'capture', side_effect=capture),
                      patch.object(bp.sp, 'run', side_effect=AssertionError('setup must not start preparation'))):
                    with self.assertRaises(SystemExit) as exit_:
                        bp.main()
                    self.assertEqual(exit_.exception.code, 2)
                    self.assertIn(message, err.getvalue())
                    self.assertFalse((root / 'out').exists())

    def test_other_base_revision_builds_its_own_sources(self):
        names = ['raytrace', 'nbody', 'spectralnorm', 'mandelbrot']
        rows = [f'{name}-main' for name in names] + ['startup/cli']
        names.append('startup_cli')
        archived = {}

        def archive(dest, rev, paths):
            archived.setdefault(rev, set()).update(p for p in paths if p.endswith('/kova'))
            for path in paths:
                if path.endswith('/kova'):
                    bp.build_cost.stage(bp.ROOT / path, dest / path, ('**/*.kova', 'kova.toml'))

        conf = dict(config(), rows=rows, builds=names)
        conf['lanes']['base']['rev'], conf['lanes']['new']['rev'] = 'start', 'candidate'
        with (TemporaryDirectory() as folder, redirect_stdout(io.StringIO()),
              patch.object(bp, 'archive', side_effect=archive), patch.object(bp, 'generator'),
              patch.object(bp, 'present', side_effect=lambda rev, paths: set(paths)),
              patch.object(bp, 'predates', return_value=False),
              patch.object(bp.inputs, 'build_launcher', return_value={'exe': 'launcher'}),
              patch.object(bp.inputs, 'tools', return_value={}),
              patch.object(bp, 'compile_runtime', return_value='exe') as compile_runtime):
            plan = bp.prepare(Path(folder), conf)
        self.assertEqual(plan['errors'], {})
        expected = {f'bench/{name}/kova' for name in names[:-1]} | {'bench/startup/cli/kova'}
        self.assertEqual(archived, dict.fromkeys(('start', 'candidate'), expected))
        self.assertEqual({(call.args[1], call.kwargs['release']) for call in compile_runtime.call_args_list},
                         {(f'/kova/{lane}/bin/kova', release) for lane in bp.LANES for release in (False, True)})

    def test_cli_builds_and_runs_both_tiers_without_an_optimiser_override(self):
        def archive(dest, rev, paths):
            file, anchor, _ = bp.build_cost.KOVA_EDITS['sort']
            source = dest / 'bench/sort/kova' / file
            source.parent.mkdir(parents=True)
            source.write_text(anchor)

        def run(argv, cwd=None, env=None, **kwargs):
            if argv[0] == bp.HEAVY:
                script_args = argv[argv.index('--') + 3:]
                with patch.object(bp.sys, 'argv', [bp.SCRIPT[-1], *map(str, script_args)]):
                    return bp.sp.CompletedProcess(argv, bp.main())
            if argv[0] == 'launcher':
                executed.append(cwd)
                Path(env['SCORE_USAGE_LOG']).write_text('10000 10 1 20\n')
                return bp.sp.CompletedProcess(argv, 0, b'725857544\n', b'')  # sort's checksum
            else:
                lane = Path(argv[0]).parents[1].name
                tier = 'release' if '--release' in argv else 'dev'
                built[lane, tier] = env.get('KOVA_INTERNAL_OPT')
                (cwd / 'exe').touch(mode=0o755)
            return bp.sp.CompletedProcess(argv, 0, b'', b'')

        def scope(script, raw, jobs, smoke):
            [job] = jobs
            lane = Path(job['steps'][0]['argv'][0]).parents[1].name
            tier = 'release' if '--release' in job['steps'][0]['argv'] else 'dev'
            self.assertEqual(job['env'].get('KOVA_INTERNAL_OPT'), built[lane, tier])
            return dict(cpu_us=11, max_rss_kib=20)

        conf = config()
        built, executed = {}, []
        with (TemporaryDirectory() as folder, redirect_stdout(io.StringIO()),
              patch.dict(os.environ, KOVA_INTERNAL_OPT='off'), patch.object(bp, 'no_core_dumps'),
              patch.object(bp, 'capture', return_value=bp.BASE_REV), patch.object(bp, 'archive', side_effect=archive),
              patch.object(bp, 'present', side_effect=lambda rev, paths: set(paths)),
              patch.object(bp, 'generator'), patch.object(bp.inputs, 'tools', return_value={}),
              patch.object(bp.inputs, 'build_launcher', return_value={'exe': 'launcher'}),
              patch.object(bp, 'uptime', return_value=LOAD), patch.object(bp.build_cost, 'uptime', return_value=LOAD),
              patch.object(bp.build_cost, 'scope', side_effect=scope), patch.object(bp.sp, 'run', side_effect=run),
              patch.object(bp, 'install', side_effect=[conf['lanes'][lane] for lane in bp.LANES])):
            out = Path(folder) / 'results'
            argv = [bp.SCRIPT[-1], str(out), '--base', 'base', '--new', 'new', '--pairs', '1', '--counter-runs', '0',
                    '--only', 'sort']
            with patch.object(bp.sys, 'argv', argv):
                self.assertEqual(bp.main(), 0)
            receipt = bp.read(out / 'receipt.json')
            self.assertEqual(built, {(lane, tier): None for lane in bp.LANES for tier in bp.TIERS})
            self.assertEqual(set(receipt['groups']), {f'{kind}/{tier}/{row}' for tier in bp.TIERS
                                                      for kind, row in [('build', 'sort'), ('run', 'sort-main')]})
            self.assertIn('`KOVA_INTERNAL_OPT` is unset for every build', (out / 'REPORT.md').read_text())
            self.assertEqual(executed, [out / 'runtime' / lane / tier / 'sort' for tier in bp.TIERS for lane in bp.LANES])

    def test_perf_keeps_user_only_fallback_and_zero_misses(self):
        with TemporaryDirectory() as folder:
            stat = Path(folder, 'sample.perf')
            text = ('12;;instructions:u;500;100.00\n34;;cycles:u;500;100.00\n'
                    '0;;branch-misses:u;500;100.00\n3;;cache-misses;500;100.00\n')
            stat.write_text(text)
            self.assertEqual(counts(stat, bp.EVENTS, user_fallback=True),
                             {'instructions:u': 12, 'cycles:u': 34, 'branch-misses:u': 0, 'cache-misses': 3})
            for invalid in (text + '0;;branch-misses;500;100.00\n', text.replace('100.00', '99.00'),
                            text.replace('100.00', '99.99', 1), text.replace('12;', '<not counted>;'),
                            text.replace('12;', '<not supported>;'), text.splitlines()[0]):
                stat.write_text(invalid)
                with self.assertRaises(ValueError):
                    counts(stat, bp.EVENTS, user_fallback=True)

    def test_compile_verdict_runs_directly_before_one_cold_edit_counter_pair(self):
        gid = 'build/release/app'
        cmds = []

        def job(info, log, smoke):
            [step] = info['steps']
            argv = step['argv']
            self.assertIn(argv[0], ['/kova/base/bin/kova', '/kova/new/bin/kova'])
            self.assertEqual(argv[1:3], ['build', '--release'])
            self.assertNotIn('SCORE_USAGE_LOG', info['env'])
            self.assertNotIn('perf', info)
            cmds.append('verdict')
            return dict(cpu_us=600, max_rss_kib=250)

        def scope(script, raw, jobs, smoke):
            [info] = jobs
            return bp.build_cost.run_job(info, raw / 'job.log', smoke)

        def perf_run(argv, cwd, env, **kwargs):
            self.assertEqual(argv[:2], ['perf', 'stat'])
            self.assertIn('{' + ','.join(bp.EVENTS) + '}', argv)
            self.assertEqual(argv[-3:-1], ['build', '--release'])
            self.assertNotIn('KOVA_INTERNAL_OPT', env)
            phase = (Path(argv[-1]) / 'main').read_text()
            cache = Path(env['XDG_CACHE_HOME'])
            self.assertEqual(cache.exists(), phase == 'edit')
            cache.mkdir(exist_ok=True)
            cmds.append((Path(argv[-4]).parents[1].name, phase))
            self.assertEqual(len(bp.read(bp.group_path(out, gid))['samples']), 12)
            perf_output(argv, 40)
            return bp.sp.CompletedProcess(argv, 0, b'', b'')

        with (TemporaryDirectory() as folder, patch.object(bp.build_cost, 'scope', side_effect=scope),
              patch.object(bp.build_cost, 'job', side_effect=job), patch.object(bp.sp, 'run', side_effect=perf_run),
              patch.object(bp, 'uptime', return_value=LOAD), patch.object(bp.build_cost, 'uptime', return_value=LOAD)):
            out = Path(folder)
            source = out / 'source'
            source.mkdir()
            (source / 'main').write_text('cold')
            spec = dict(source=str(source), binary='app', edit=('main', 'cold', 'edit'))
            conf = config()
            plan = dict(builds={'app': {'lanes': {'base': spec, 'native': spec}}}, runtime={}, errors={})
            bp.save(out / 'config.json', conf)
            bp.save(out / 'plan.json', plan)
            result = bp.measure(out, conf, plan, gid, False)
            bp.run_counters(out)
            counters = bp.read_counters(out, {gid: result}, 1, 'missing')
        self.assertEqual(cmds, ['verdict'] * 12 + [('base', 'cold'), ('base', 'edit'), ('new', 'cold'), ('new', 'edit')])
        self.assertEqual([(s['cpu_us'], s['max_rss_kib']) for s in result['samples']], [(600, 250)] * 12)
        self.assertEqual(counters[gid]['edit'][0][1]['counts']['instructions:u'], 40)

    def test_runtime_counters_repeat_separately_and_report_no_verdict(self):
        gid = 'run/dev/build_scale/10k'

        def run(argv, cwd, env, **kwargs):
            if argv[0] == 'perf':
                self.assertEqual(argv[-5], 'launcher')
                self.assertNotIn('SCORE_USAGE_LOG', env)
                perf_output(argv, 250 if cwd.name == 'base' else 300)
            else:
                self.assertEqual(argv[0], 'launcher')
                Path(env['SCORE_USAGE_LOG']).write_text('10000 10 1 20\n')
            return bp.sp.CompletedProcess(argv, 0, b'42\n', b'')

        with (TemporaryDirectory() as folder, patch.object(bp, 'uptime', return_value=LOAD),
              patch.object(bp.sp, 'run', side_effect=run) as proc, redirect_stdout(io.StringIO())):
            out = Path(folder)
            row = dict(action={'kind': 'scale', 'argv': []}, seed={},
                       exes={'dev': [str(out / lane / 'exe') for lane in bp.LANES]})
            for lane in bp.LANES:
                (out / lane).mkdir()
            plan = dict(builds={}, runtime={'build_scale/10k': row}, launcher='launcher', errors={})
            # Only dev ran; report should otherwise find the release chunk missing.
            with patch.object(bp, 'groups', return_value=[gid]):
                bp.save(out / 'config.json', conf := config(counter_runs=2))
                bp.save(out / 'plan.json', plan)
                bp.measure(out, conf, plan, gid, False)
                bp.run_counters(out)
                self.assertEqual(bp.report(out), 0)
            self.assertEqual([c.args[0][0] for c in proc.call_args_list], ['launcher'] * 6 + ['perf'] * 4)
            receipt = bp.read(out / 'receipt.json')
            self.assertEqual(receipt['schema'], 3)
            self.assertEqual(receipt['groups'][gid]['samples'], [[{'cpu_us': 11, 'rss_kib': 20}] * 2] * 3)
            self.assertNotIn('counters', receipt['groups'][gid])
            pairs = receipt['counters'][gid]['—']
            self.assertEqual([[s['counts']['instructions:u'] for s in p] for p in pairs], [[250, 300]] * 2)
            rows, counters = (out / 'REPORT.md').read_text().split('## Counters (separate runs)')
            self.assertNotIn('instructions:u', rows)
            self.assertNotIn('Verdict', counters)
            self.assertIn('250 → 300 (+20.0%)', counters)
            self.assertIn('0 → 0 [u]', counters)
            self.assertEqual(bp.counter_cell([({'counts': {'branch-misses:u': 1}},
                                               {'counts': {'branch-misses': 2}})], 'branch-misses'), '—')
            proc.reset_mock()
            bp.measure(out, conf, plan, gid, True)
            self.assertEqual([c.args[0][0] for c in proc.call_args_list], ['launcher'] * 2)

    def test_compile_counter_errors_are_unavailable_without_changing_verdict(self):
        gid = 'build/dev/app'

        def build(script, out, conf, plan, name, tier, k, rep):
            return {'samples': [dict(lane=lane, cache=cache, round=rep, cpu_us=1000, max_rss_kib=1024)
                                for lane in ('base', 'native') for cache in ('cold', 'edit')]}

        def denied(argv, **kwargs):
            return bp.sp.CompletedProcess(argv, 255, b'', b'No permission to enable instructions:u event.')

        def unsupported(argv, **kwargs):
            Path(argv[argv.index('-o') + 1]).write_text('<not supported>;;instructions:u;0;100.00\n')
            return bp.sp.CompletedProcess(argv, 0, b'', b'')

        def bad_event(argv, **kwargs):
            Path(argv[argv.index('-o') + 1]).write_text('event syntax error: bad event')
            return bp.sp.CompletedProcess(argv, 129, b'', b'')

        hung = bp.sp.TimeoutExpired('perf stat', 180, stderr=b'perf: warning before timeout\n')
        for failure, reason in ((denied, 'No permission to enable instructions:u event.'),
                                (unsupported, '<not supported>'), (bad_event, 'event syntax error: bad event'),
                                (FileNotFoundError('perf not found'), 'perf not found'),
                                (hung, 'perf: warning before timeout')):
            with (self.subTest(reason=reason), TemporaryDirectory() as folder, redirect_stdout(io.StringIO()),
                  patch.object(bp.build_cost, 'measure', side_effect=build), patch.object(bp, 'groups', return_value=[gid]),
                  patch.object(bp, 'uptime', return_value=LOAD), patch.object(bp.sp, 'run', side_effect=failure)):
                out = Path(folder)
                source = out / 'source'
                source.mkdir()
                spec = dict(source=str(source), binary='app', edit=('main', 'cold', 'edit'))
                plan = dict(builds={'app': {'lanes': {'base': spec, 'native': spec}}}, errors={})
                bp.save(out / 'config.json', conf := config())
                bp.save(out / 'plan.json', plan)
                bp.measure(out, conf, plan, gid, False)
                bp.run_counters(out)
                self.assertEqual(bp.report(out), 0)
                receipt = bp.read(out / 'receipt.json')
                self.assertEqual(len(receipt['rows']), 4)
                self.assertTrue(all(r['median_delta'] == 0 for r in receipt['rows']))
                self.assertIn(reason, receipt['counters'][gid]['cold'][0][0]['unavailable'])
                text = (out / 'REPORT.md').read_text()
                self.assertIn(reason, text)
                self.assertIn('unavailable', text)
                self.assertNotIn('## Failures', text)
                self.assertNotIn('builds failed', text)

    def test_counter_scope_failure_preserves_all_verdict_groups(self):
        row = 'build_scale/10k'
        samples = [[{'cpu_us': 11, 'rss_kib': 20}] * 2]
        for quiet in (False, True):
            for exit_code, reason in ((124, 'wall cap'), (1, 'fake counter scope failure')):
                with (self.subTest(quiet=quiet, exit_code=exit_code), TemporaryDirectory() as folder,
                      redirect_stdout(io.StringIO()), patch.object(bp, 'uptime', return_value=LOAD),
                      patch.object(bp, 'no_core_dumps'), patch.object(bp, 'capture', return_value=bp.BASE_REV)):
                    out = Path(folder) / 'results'
                    exes = []
                    for lane in bp.LANES:
                        exe = Path(folder) / lane / 'exe'
                        exe.parent.mkdir()
                        exes.append(str(exe))
                    plan = dict(builds={}, errors={}, launcher='launcher', runtime={
                        row: dict(action={'kind': 'scale', 'argv': []}, seed={}, exes=dict.fromkeys(bp.TIERS, exes))})
                    gids = [f'run/{tier}/{row}' for tier in bp.TIERS]
                    calls = []
                    perf_runs = 0

                    def run(argv, **kwargs):
                        nonlocal perf_runs
                        if argv[0] == bp.HEAVY:
                            script_args = argv[argv.index('--') + 3:]
                            calls.append((argv[1], script_args[0]))
                            with patch.object(bp.sys, 'argv', [bp.SCRIPT[-1], *map(str, script_args)]):
                                try:
                                    return bp.sp.CompletedProcess(argv, bp.main(), stderr='')
                                except SystemExit as e:
                                    detail = '' if e.code == 124 else reason + '\n'
                                    return bp.sp.CompletedProcess(argv, e.code, stderr=detail)
                        if argv[0] == 'perf':
                            perf_runs += 1
                            if perf_runs == 2:
                                # The supervisor kills the worker before this reading can be saved.
                                raise SystemExit(exit_code)
                            perf_output(argv, 40)
                        else:
                            self.assertEqual(argv[0], 'launcher')
                            Path(kwargs['env']['SCORE_USAGE_LOG']).write_text('10000 10 1 20\n')
                        return bp.sp.CompletedProcess(argv, 0, b'42\n', b'')

                    conf = config()
                    argv = [bp.SCRIPT[-1], str(out), '--base', 'base', '--new', 'new', '--pairs', '1',
                            '--only', row, *(['--quiet'] if quiet else [])]
                    with (patch.object(bp, 'install', side_effect=[conf['lanes'][lane] for lane in bp.LANES]),
                          patch.object(bp, 'prepare', return_value=plan), patch.object(bp.sp, 'run', side_effect=run),
                          patch.object(bp.sys, 'argv', argv), patch.object(bp.sys, 'stderr', new=io.StringIO())):
                        code = bp.main()
                    self.assertEqual(perf_runs, 2)
                    self.assertEqual(code, 0)
                    self.assertEqual(calls, [('test', '_prepare'), *(
                        [('measure-quiet', '_timing')] if quiet else [('measure', '_measure')] * 2),
                        ('measure', '_counters')])
                    receipt = bp.read(out / 'receipt.json')
                    self.assertEqual({gid: r['samples'] for gid, r in receipt['groups'].items()}, dict.fromkeys(gids, samples))
                    self.assertEqual(len(receipt['rows']), 4)
                    dev, release = (receipt['counters'][gid]['—'][0] for gid in gids)
                    self.assertEqual(dev[0]['counts']['instructions:u'], 40)
                    for missing in [dev[1], *release]:
                        self.assertIn(reason, missing['unavailable'])
                    text = (out / 'REPORT.md').read_text()
                    self.assertIn(reason, text)
                    self.assertIn('unavailable', text)
                    self.assertNotIn('## Failures', text)

    def test_fragmented_host_is_flagged_or_stops_required_timing(self):
        row = 'build_scale/10k'
        gids = [f'run/{tier}/{row}' for tier in bp.TIERS]

        def snapshots():
            # Sixty stalls and sixty fallbacks in each one-second chunk, far over one per second.
            for n in range(100):
                yield dict(time=n, free_2m={'Normal': 0}, compact_stall=60 * n, compact_fail=60 * n,
                           thp_fault_alloc=7 * n, thp_fault_fallback=60 * n)

        def run(argv, **kwargs):
            if argv[0] == bp.HEAVY:
                script_args = argv[argv.index('--') + 3:]
                with patch.object(bp.sys, 'argv', [bp.SCRIPT[-1], *map(str, script_args)]):
                    return bp.sp.CompletedProcess(argv, bp.main())
            Path(kwargs['env']['SCORE_USAGE_LOG']).write_text('10000 10 1 20\n')
            return bp.sp.CompletedProcess(argv, 0, b'42\n', b'')

        for mode in ('auto', '1'):
            for quiet in (False, True):
                with (self.subTest(mode=mode, quiet=quiet), TemporaryDirectory() as folder,
                      redirect_stdout(io.StringIO()), patch.dict(os.environ, KOVA_BENCH_MODE=mode),
                      patch.object(bp, 'uptime', return_value=LOAD), patch.object(bp, 'memory', side_effect=snapshots()),
                      patch.object(bp, 'no_core_dumps'), patch.object(bp, 'capture', return_value=bp.BASE_REV)):
                    out = Path(folder) / 'results'
                    exes = []
                    for lane in bp.LANES:
                        exe = Path(folder) / lane / 'exe'
                        exe.parent.mkdir()
                        exes.append(str(exe))
                    plan = dict(builds={}, errors={}, launcher='launcher', runtime={
                        row: dict(action={'kind': 'scale', 'argv': []}, seed={}, exes=dict.fromkeys(bp.TIERS, exes))})
                    conf = config()
                    argv = [bp.SCRIPT[-1], str(out), '--base', 'base', '--new', 'new', '--pairs', '1',
                            '--counter-runs', '0', '--only', row, *(['--quiet'] if quiet else [])]
                    stderr = io.StringIO()
                    with (patch.object(bp, 'install', side_effect=[conf['lanes'][lane] for lane in bp.LANES]),
                          patch.object(bp, 'prepare', return_value=plan), patch.object(bp.sp, 'run', side_effect=run),
                          patch.object(bp.sys, 'argv', argv), patch.object(bp.sys, 'stderr', new=stderr)):
                        code = bp.main()
                    text = (out / 'REPORT.md').read_text()
                    self.assertIn('Free 2 MiB blocks (order 9 and up) per zone at the start: Normal 0', text)
                    if mode == 'auto':
                        self.assertEqual(code, 0)
                        self.assertIn('**Fragmented host: 2 of 2 chunks**', text)
                        self.assertNotIn('Timing stopped', text)
                        self.assertEqual(stderr.getvalue(), '')
                    else:
                        self.assertEqual(code, 1)
                        self.assertIn('**Fragmented host: 1 of 1 chunks**', text)
                        self.assertIn('Timing stopped after the first', text)
                        self.assertIn(f'| {gids[1]} | not measured |', text)
                        self.assertIn(f'{gids[0]}: host memory is fragmented (60 compaction stalls', stderr.getvalue())
                    self.assertIn(f'| {gids[0]} | 1.0 | 60 | 60 | 7 | 60 |', text)

    def test_schema_one_receipts_still_load_all_verdict_pairs(self):
        for path in sorted((bp.ROOT / 'bench/results/baseline-pair').glob('**/receipt.json')):
            old = bp.read(path)
            if old['schema'] != 1:
                continue
            actual = {(stat, tier, cache, row): [[b[metric], n[metric]] for b, n in pairs]
                      for stat, metric, tier, cache, row, pairs in bp.lines(old['groups'])}
            expected = {(r['stat'], r['tier'], r['cache'], r['row']): r['pairs'] for r in old['rows']}
            self.assertEqual(actual, expected, path)
