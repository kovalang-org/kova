"""Unit checks for scoreboard row selection, oracles, counters and receipts."""

from contextlib import redirect_stdout
from copy import deepcopy
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess as sp
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest import mock

import bench as board
import common
import core_llvm
import references
from regex_logs.generate import generate as generate_log
import scoreboard_inputs as inputs
from spills import classify, count_body
from startup.measure import report as startup_report


def setUpModule():
    # Timing chunks snapshot host memory from /proc; keep this host's fragmentation out of these checks.
    unittest.enterModuleContext(mock.patch.object(common, 'PROC', Path('/nonexistent')))
    # The shared host's timing tool, wherever the tests run.
    unittest.enterModuleContext(mock.patch.object(board, 'SHARED_HOST', True))


class CoreLLVMTest(unittest.TestCase):
    def test_quick_round_uses_nonquiet_timing(self):
        for row in ('sort-main', 'frontend'):
            with self.subTest(row=row), TemporaryDirectory() as d:
                out = Path(d).resolve() / 'run'
                argv = ['core_llvm.py', str(out), '--only', row, '--reps', '1']
                with (mock.patch.object(sys, 'argv', argv), mock.patch.object(board.sp, 'run') as run,
                      mock.patch.object(inputs, 'frozen_archive') as frozen):
                    core_llvm.main()
                self.assertEqual(frozen.call_count, 1 if row == 'sort-main' else 0)
                prepare, timing = [call.args[0] for call in run.call_args_list]
                self.assertEqual(prepare[:3], [board.HEAVY, 'build', '--'])
                self.assertEqual(prepare[-3:], [out, (inputs.ROOT / 'kova-out/compiler/bin/kova').resolve(), row])
                self.assertEqual(timing[:3], [board.HEAVY, 'measure', '--'])
                self.assertEqual(timing[-3:], ['_measure', out, '1'])

    def test_default_timing_matches_published_quiet_method(self):
        with TemporaryDirectory() as d:
            for opts in ([], ['--hold-tests']):
                with self.subTest(opts=opts), mock.patch.object(sys, 'argv', ['core_llvm.py', d, *opts]), \
                        mock.patch.object(board.sp, 'run') as run, mock.patch.object(inputs, 'frozen_archive'):
                    core_llvm.main()
                    prepare, timing = [call.args[0] for call in run.call_args_list]
                    self.assertEqual(tuple(prepare[prepare.index('_prepare') + 3:]), core_llvm.ROWS)
                    self.assertEqual(timing[:3 + len(opts)], [board.HEAVY, 'measure-quiet', *opts, '--'])
                    self.assertEqual(timing[-1], '7')

    def test_refuses_before_building_without_the_frozen_archive(self):
        with (TemporaryDirectory() as d, mock.patch.object(sys, 'argv', ['core_llvm.py', d]),
              mock.patch.object(board.sp, 'run') as run,
              mock.patch.object(inputs, 'frozen_archive', side_effect=inputs.FrozenMissing('missing'))):
            with self.assertRaises(inputs.FrozenMissing):
                core_llvm.main()
        run.assert_not_called()

    def test_preparation_records_the_source_checkout_not_the_callers_checkout(self):
        with TemporaryDirectory() as d, mock.patch.multiple(
                inputs, open_frozen=mock.DEFAULT, build_launcher=mock.DEFAULT, compiler_info=mock.DEFAULT,
                tools=mock.DEFAULT, provenance=mock.DEFAULT), mock.patch.object(core_llvm, 'capture') as capture, \
                mock.patch.object(board, 'save'):
            core_llvm.prepare(Path(d) / 'out', Path('kova'), [])
        capture.assert_called_once_with('git', '-C', inputs.ROOT, 'rev-parse', 'HEAD')

    def test_rejects_wrong_llvm_tracing_mode(self):
        for release, ir in ((True, '  %trace = alloca { ptr, ptr, ptr }, align 8\n'), (False, '')):
            with self.subTest(release=release), TemporaryDirectory() as d:
                out = Path(d) / 'lane'

                def build(*args, **kwargs):
                    (out / 'core.ll').write_text(ir)
                    (out / 'sieve').touch()

                with mock.patch.object(inputs, 'logged', side_effect=build), mock.patch.object(inputs, 'require_static'):
                    with self.assertRaisesRegex(ValueError, 'expected .* call tracing'):
                        core_llvm.core_binary(out, Path('source'), 'sieve', Path('kova'), oracle=True, release=release)


class ScoreboardTest(unittest.TestCase):
    def test_every_port_has_a_work_mark(self):
        for _, name, keys in inputs.packages():
            lanes = {lane for lane in (*board.headline_summary.LANES[1:], 'zig') if inputs.reference_source(name, lane)}
            for key in keys:
                self.assertEqual(set(inputs.PORTS.get(key, {})), lanes, key)

    def test_port_scores_filter_work_not_winners(self):
        # One program with two inputs, one different port, one loop and one excluded port.
        times = {'loc/5000': 1, 'loc/200000': 4, 'lru-main': 8, 'int_loops/sum': 16, 'concurrency/spawn': 32}
        rows, results = {}, {}
        for _, name, keys in inputs.packages():
            for key in keys:
                if key not in times:
                    continue
                rows[key] = dict(package=name, ports=inputs.PORTS[key], kernel=key in inputs.KERNELS)
                results[key] = dict(errors={}, spread=[{}], samples=[
                    dict(lane=lane, series=0, round=0, cpu_us=t) for lane, t in [('native', 2), ('rust', times[key])]])
        data = dict(config=dict(reps=1), results=results,
                    prepare=dict(rows=rows, packages={row['package']: {} for row in rows.values()}))
        ordinary, same = inputs.port_summary(data)
        self.assertIn('Rust 2.000× (2) / 1.587× (3)', ordinary)
        self.assertIn('Rust 2.828× (2) / 2.000× (3)', same)

    def test_hold_tests_wraps_only_timing(self):
        for opts in ([], ['--hold-tests']):
            with self.subTest(opts=opts), TemporaryDirectory() as d:
                out = Path(d) / 'run'
                argv = ['bench.py', str(out), '--kova', sys.executable, '--full', '--runtime-only', '--only', 'map', *opts]
                with mock.patch.object(sys, 'argv', argv), redirect_stdout(io.StringIO()) as printed, \
                        mock.patch.dict(os.environ), \
                        mock.patch.object(board.sp, 'run', return_value=mock.Mock(returncode=0)) as prepare, \
                        mock.patch.object(board, 'wait_for', return_value=0) as timing:
                    os.environ.pop('KOVA_REMOTE_HOST', None)
                    board.main()
                prepare.assert_called_once_with([board.HEAVY, 'test', '--', *board.SCRIPT, '_prepare', out])
                timing.assert_called_once_with(
                    [board.HEAVY, 'measure-quiet', *opts, '--', *board.SCRIPT, '_timing', out], None)
                self.assertIn('arm64: not run', printed.getvalue())
                conf = board.read(out / 'config.json')
                self.assertEqual('hold_tests' in conf, bool(opts))
                self.assertEqual(conf.get('hold_tests', False), bool(opts))

    def test_full_times_arm64_beside_x86(self):
        # With the Mac named, a full run starts targets.py's timed tier before preparing, passes it the signals while
        # preparation and timing run, then waits for it and compares its reports with this run's receipt.
        with TemporaryDirectory() as d:
            out = Path(d) / 'run'
            argv = ['bench.py', str(out), '--kova', sys.executable, '--full', '--runtime-only', '--only', 'sort-main']
            arm64 = mock.Mock()
            codes = iter([0, 0, 3])

            def wait(*args):
                (out / 'receipt.json').write_text('{}')  # the timing session's
                return next(codes)

            with mock.patch.object(sys, 'argv', argv), redirect_stdout(io.StringIO()), \
                    mock.patch.dict(os.environ, KOVA_REMOTE_HOST='mac'), \
                    mock.patch.object(board.sp, 'Popen', return_value=arm64) as start, \
                    mock.patch.object(board.sp, 'run') as report, \
                    mock.patch.object(board, 'capture', return_value='c' * 40), \
                    mock.patch.object(board, 'wait_for', side_effect=wait) as waited:
                code = board.main()
            self.assertEqual(code, 3)
            # No commit stamped beside --kova here: the Mac builds HEAD.
            self.assertEqual(start.call_args.args[0][2:], [str(board.TARGETS), 'remote', '--full', '--at', 'c' * 40,
                                                          str(out), '--only', 'sort-main', '--runtime-only'])
            self.assertEqual([c.args for c in waited.call_args_list],
                             [([board.HEAVY, 'test', '--', *board.SCRIPT, '_prepare', out], arm64),
                              ([board.HEAVY, 'measure-quiet', '--', *board.SCRIPT, '_timing', out], arm64), (arm64,)])
            self.assertEqual(report.call_args.args[0][2:],
                             [str(board.TARGETS), 'report', str(out), '--x86', str(out / 'receipt.json')])

    def test_kova_commit_is_a_clean_build_stamp(self):
        with TemporaryDirectory() as d:
            kova = Path(d) / 'kova'
            self.assertIsNone(board.kova_commit(kova))
            (Path(d) / 'kova-runtime').mkdir()
            for text, want in [('a' * 40 + '\n', 'a' * 40), ('a' * 40 + '\nmodified\n', None), ('', None)]:
                (Path(d) / 'kova-runtime/commit').write_text(text)
                self.assertEqual(board.kova_commit(kova), want)

    def test_inventory(self):
        self.assertEqual(len({name for _, name, _ in inputs.packages()}), 31)
        rows = inputs.select(None, True)
        self.assertEqual(len(rows), 79)
        quick = inputs.select(None, False)
        self.assertEqual(len(quick), 65)
        self.assertIn('frontend', quick)
        self.assertIn('frontend', core_llvm.ROWS)
        standalone = {'raytrace-main', 'nbody-main', 'spectralnorm-main', 'mandelbrot-main', 'regex_logs-main',
                      'byte_hash/order', 'byte_hash/shifts', 'num_text/prices', 'num_text/roundtrip',
                      *(f'int_loops/{k}' for k in ('sum', 'dot', 'histogram', 'prefix', 'adler')),
                      *(f'index_loops/{k}' for k in ('edit', 'life', 'bfs')),
                      'shortest_paths/hand', 'shortest_paths/std',
                      'alignment/trace', 'alignment/score',
                      'string_keys/count', 'string_keys/sort',
                      'output_volume/lines', 'output_volume/fasta', 'output_volume/print',
                      'ownership_churn/nested', 'ownership_churn/records',
                      *(f'concurrency/{k}' for k in ('pingpong', 'spawn', 'mapreduce', 'lock')),
                      'wide_ints/pidigits', 'wide_ints/mulhash',
                      'unicode_text/fold', 'unicode_text/graphemes', 'unicode_text/width',
                      'math_fns/blackscholes', 'math_fns/softmax', 'math_fns/trig',
                      'startup/hello', 'startup/cli'}
        self.assertTrue(standalone <= set(quick))
        self.assertTrue(standalone.isdisjoint(core_llvm.ROWS))
        self.assertEqual([k for k in quick if k.startswith('loc/')], ['loc/5000'])
        self.assertFalse([k for k in quick if k.endswith('/full')])
        self.assertEqual(inputs.select(['map', 'map-main', 'text_walks/words'], False),
                         ['map-main', 'text_walks/words'])
        self.assertEqual(inputs.select(['lox/equality'], True), ['lox/equality/smoke', 'lox/equality/full'])
        self.assertEqual(inputs.select(['lox/equality'], False), ['lox/equality/smoke'])
        # An exact row is selected in any mode.
        self.assertEqual(inputs.select(['loc', 'loc/zig-lib'], False), ['loc/5000', 'loc/zig-lib'])
        self.assertEqual(inputs.action_key('loc/zig-lib'), 'loc-zig-w1')
        with self.assertRaisesRegex(ValueError, 'unknown row'):
            inputs.select(['missing'], False)

    def test_oracles(self):
        row = dict(kind='quiet', graph='map-main', checksum=25154809613445)
        self.assertEqual(inputs.oracle(row, 'native', b'25154809613445\n'), 9_000_000)
        for lane, output in (('native', b'1\n'), ('native', b''), ('new', b''), (inputs.UNCHECKED_LANE, b''),
                             ('llvm-o2-release', b'')):
            with self.assertRaisesRegex(ValueError, 'failed quiet oracle'):
                inputs.oracle(row, lane, output)
        # The captured build and an older base revision check the checksum inside the program; so do today's set and
        # json mains.
        for lane in ('clang', 'matched', 'base'):
            self.assertEqual(inputs.oracle(row, lane, b''), 9_000_000)
        set_row = dict(kind='quiet', graph='set-main', checksum=2000000)
        json_row = dict(kind='quiet', graph='json-main', checksum=111208837418525)
        for lane in ('base', 'new', 'native', inputs.UNCHECKED_LANE, 'llvm-o2-release'):
            self.assertEqual(inputs.oracle(set_row, lane, b''), 9_000_000)
            self.assertEqual(inputs.oracle(json_row, lane, b''), 45_000)
            for quiet in (set_row, json_row):
                with self.assertRaisesRegex(ValueError, 'failed quiet oracle'):
                    inputs.oracle(quiet, lane, b'1\n')
        self.assertEqual(inputs.oracle(row, 'go', b'25154809613445\n'), 9_000_000)
        self.assertEqual(inputs.oracle(row, 'c-handwritten', b'25154809613445\n'), 9_000_000)
        with self.assertRaisesRegex(inputs.NotComparable, 'differs from scoreboard'):
            inputs.oracle(row, 'c-handwritten', b'1\n')
        with self.assertRaisesRegex(ValueError, 'failed quiet oracle'):
            inputs.oracle(row, 'go', b'')
        # Every port prints the checksum, on set and json too: only a Kova main may check it inside.
        for lane in ('cpp', 'zig-port', 'blood'):
            self.assertEqual(inputs.oracle(row, lane, b'25154809613445\n'), 9_000_000)
            for r in (row, set_row):
                with self.assertRaisesRegex(ValueError, 'failed quiet oracle'):
                    inputs.oracle(r, lane, b'')
        row = dict(kind='lox', benchmark='zoo_batch', size='smoke', expected=[])
        self.assertEqual(inputs.oracle(row, 'clang', b'12000\n2\n0.1\n'), 12000)
        with self.assertRaises(ValueError):
            inputs.oracle(row, 'clang', b'12001\n2\n0.1\n')
        for broken in (b'bad\n2\n0.1\n', b'12000\n2\n0.1\nextra\n'):
            with self.assertRaises(ValueError):
                inputs.oracle(row, 'clang', broken)
        equality = dict(row, benchmark='equality', expected=['loop', 'elapsed', 'equals'])
        with self.assertRaises(ValueError):
            inputs.oracle(equality, 'go', b'loop\n0.1\nelapsed\n0.2\nequals\n')
        zoo = dict(row, benchmark='zoo', expected=['30000'])
        with self.assertRaises(ValueError):
            inputs.oracle(zoo, 'rust', b'30000.9\n0.1\n')
        self.assertEqual(inputs.oracle(dict(kind='text', argv=['lines'], checksum=317232048),
                                       'native', b'317232048 0\n'), 3_360_000)

    def test_standalone_rows_prepare_without_the_frozen_archive(self):
        with (TemporaryDirectory() as d, redirect_stdout(io.StringIO()),
              mock.patch.object(inputs, 'open_frozen') as frozen,
              mock.patch.object(inputs, 'build_launcher'), mock.patch.object(inputs, 'compiler_info'),
              mock.patch.object(inputs, 'tools', return_value={'cpu': 'example CPU'}), mock.patch.object(board, 'capture'),
              mock.patch.object(board, 'native', return_value={}),
              mock.patch.object(inputs, 'handwritten', return_value={}), mock.patch.object(inputs, 'port', return_value={}),
              mock.patch.object(inputs, 'generated_log', return_value=Path('access.log')),
              mock.patch.object(inputs, 'zig_frontend', return_value={}),
              mock.patch.object(inputs, 'frontend_fixture', return_value=(Path('snapshot'), Path('paths'))),
              mock.patch.object(inputs, 'seed_rust') as seed_rust):
            conf = dict(only=list(inputs.STANDALONE_OUTPUTS), compile_only=[], runtime_only=False, build_only=False,
                        kova='kova', cached=False, smoke=True, timing_cpu=5)
            for pair in (None, 'older-kova'):
                prep = board.prepare(Path(d) / ('pair' if pair else 'live'), dict(conf, pair=pair))
                self.assertIsNone(prep['frozen'])
                self.assertEqual(set(prep['rows']), set(inputs.STANDALONE_OUTPUTS))
                for name in inputs.STANDALONE_PACKAGES:
                    lanes = prep['packages'][name]['lanes']
                    ports = ['zig'] if name == 'frontend' else ['c-handwritten'] * (name in inputs.HANDWRITTEN) + ['go', 'rust']
                    unchecked = [inputs.UNCHECKED_LANE] * (name in inputs.UNCHECKED)
                    self.assertEqual(list(lanes), ['native', 'base'] if pair else ['native', *unchecked, *ports])
                    self.assertEqual(prep['packages'][name]['errors'], {})
                    for field in ('keys', 'cached'):
                        self.assertNotIn('native', prep['packages'][name][field])
                        self.assertNotIn(inputs.UNCHECKED_LANE, prep['packages'][name][field])
                    build_ports = [lane for lane in ports if lane in board.build_cost.PORTS]
                    self.assertEqual(list(prep['build_rows'][name]['lanes']),
                                     ['native', 'base'] if pair else ['native', *build_ports])
            # The checks off lane builds a copy of the package whose manifest turns checks off.
            built = {call.args[3]: call.args[2] for call in board.native.call_args_list
                     if call.args[0].name == inputs.UNCHECKED_LANE}
            self.assertEqual(set(built), set(inputs.UNCHECKED))
            for name, copy in built.items():
                self.assertEqual((copy / 'kova.toml').read_text(),
                                 (inputs.BENCH / name / 'kova/kova.toml').read_text() + '\n[release]\nchecks = false\n')
                self.assertEqual(inputs.file_hashes(copy, '*.kova'), inputs.file_hashes(inputs.BENCH / name / 'kova', '*.kova'))
            # Never in a headline run.
            with mock.patch.object(board.headline_summary, 'provenance', return_value=None):
                control = dict(conf, pair=None, headline=True, lanes=['native', 'c-handwritten'], runtime_only=True)
                prep = board.prepare(Path(d) / 'headline', control)
                self.assertEqual(list(prep['packages']['raytrace']['lanes']), control['lanes'])
            for name in inputs.UNCHECKED:
                self.assertNotIn(inputs.UNCHECKED_LANE, prep['packages'][name]['lanes'])
            frozen.assert_not_called()
            seed_rust.assert_not_called()
            # A registered C port whose directory is gone fails its lane; it is not dropped.
            with mock.patch.object(inputs, 'reference_source', return_value=None):
                prep = board.prepare(Path(d) / 'missing', dict(conf, only=['raytrace-main'], pair=None))
            self.assertEqual(set(prep['packages']['raytrace']['errors']), {'c-handwritten', 'go', 'rust'})

    def test_checks_off_copy_keeps_dependencies_and_uses_fresh_sources(self):
        with TemporaryDirectory() as d:
            root = Path(d)
            src, dep = root / 'checkout/pkg', root / 'checkout/shared/dep'
            src.mkdir(parents=True)
            dep.mkdir(parents=True)
            manifest = 'name = "pkg"\nversion = "0.1.0"\n[ deps ] # local libraries\n'
            (src / 'kova.toml').write_text(manifest + 'dep = { path = "../shared/dep" } # sibling\n')
            (src / 'kova-out').mkdir()
            (src / 'kova-out/pkg').write_text('old build')
            main = src / 'main.kova'
            for revision in ('old', 'new'):
                main.write_text(revision)
                copy = inputs.unchecked_package(src, root / 'runs' / revision / 'unchecked-source')
                copied = (copy / 'kova.toml').read_text()
                self.assertTrue(copied.startswith(manifest))
                path = copied.split('path = "', 1)[1].split('"', 1)[0]
                self.assertFalse(Path(path).is_absolute())
                self.assertEqual((copy / path).resolve(strict=True), dep.resolve())
                self.assertTrue(copied.endswith('[release]\nchecks = false\n'))
                self.assertEqual((copy / main.name).read_text(), revision)
                self.assertFalse((copy / 'kova-out').exists())
            self.assertEqual((src / 'kova.toml').read_text(), manifest + 'dep = { path = "../shared/dep" } # sibling\n')

    def test_checks_off_copy_preserves_existing_release_table(self):
        with TemporaryDirectory() as d:
            root = Path(d)
            src = root / 'pkg'
            src.mkdir()
            manifest = src / 'kova.toml'
            settings = 'name = "pkg"\nversion = "0.1.0"\n[ release ] # build settings\n'
            manifest.write_text(settings + 'checks = true # default\n')
            copy = inputs.unchecked_package(src, root / 'out')
            self.assertEqual((copy / manifest.name).read_text(), settings + 'checks = false # default\n')
            manifest.write_text(settings + '\n[deps]\n')
            copy = inputs.unchecked_package(src, root / 'default')
            self.assertEqual((copy / manifest.name).read_text(), settings + 'checks = false\n\n[deps]\n')
            manifest.write_text(settings + 'checks = false\n')
            with self.assertRaisesRegex(ValueError, 'already disables release checks'):
                inputs.unchecked_package(src, root / 'another')

    def test_rows_read_the_in_tree_copy_without_the_frozen_archive(self):
        # Not published: only what needs it stops, saying so, with no fetch command.
        quick = [k for k in inputs.select(None, False) if k not in inputs.STANDALONE_OUTPUTS]
        with TemporaryDirectory() as d:
            root = Path(d)
            with (mock.patch.multiple(inputs, ROOT=root, FROZEN=root / 'bench/frozen'),
                  mock.patch.object(inputs, 'capture', return_value=str(root / '.git'))):
                for references in (False, True):
                    (out := root / str(references)).mkdir()
                    m = inputs.open_frozen(out, quick, references, ['llm_server'], ['sort-main'])
                    self.assertTrue(inputs.in_tree(m))
                    for key in quick:
                        if 'input' in (a := inputs.action(out, m, key)):
                            self.assertTrue(Path(a['argv'][0]).exists())
                with self.assertRaises(inputs.FrozenMissing) as stop:
                    inputs.frozen_archive()
        message = str(stop.exception)
        self.assertIn('not published', message)
        self.assertIn('Only the Kova via C and matched C lanes need it', message)
        self.assertIn('bench/README.md', message)
        self.assertNotIn('download', message)

    def test_a_made_input_that_differs_from_the_frozen_one_stops(self):
        generate = inputs.generate

        def short(dest, files):
            generate(dest, 3)

        with TemporaryDirectory() as d, mock.patch.object(inputs, 'generate', side_effect=short):
            with self.assertRaisesRegex(ValueError, 'synthetic-smoke: the input made from bench/loc/generate.py differs'):
                inputs.open_frozen(Path(d), ['loc/5000'], False)

    def test_rows_prepare_without_the_frozen_archive_but_its_c_lanes(self):
        with (TemporaryDirectory() as d, redirect_stdout(io.StringIO()),
              mock.patch.object(inputs, 'frozen_archive', return_value=None),
              mock.patch.object(inputs, 'build_launcher'), mock.patch.object(inputs, 'compiler_info'),
              mock.patch.object(inputs, 'tools', return_value={'cpu': 'example CPU'}), mock.patch.object(board, 'capture'),
              mock.patch.object(board, 'native', return_value={}),
              mock.patch.object(inputs, 'handwritten', return_value={}), mock.patch.object(inputs, 'port', return_value={}),
              mock.patch.object(inputs, 'seed_rust') as seed_rust):
            rows = ['sort-main', 'map-main', 'lru-main', 'trees-main', 'sieve-main']
            conf = dict(only=rows, compile_only=[], runtime_only=False, build_only=False, kova='kova', cached=False,
                        full=False, smoke=True, pair=None, timing_cpu=5)
            prep = board.prepare(Path(d), conf)
            self.assertTrue(prep['frozen']['in_tree'])
            self.assertEqual(set(prep['rows']), set(rows))
            for name in (row.removesuffix('-main') for row in rows):
                package = prep['packages'][name]
                self.assertEqual((list(package['lanes']), package['errors']), (['native', 'c-handwritten', 'go', 'rust'], {}))
                self.assertEqual(package['excluded'], dict.fromkeys(inputs.C_LANES, inputs.NEEDS_ARCHIVE))
                self.assertEqual(prep['build_rows'][name]['excluded'], {'clang': inputs.NEEDS_ARCHIVE})
            # The pinned hash seed reaches the Rust lanes, required where the capture hashes (map, lru).
            calls = seed_rust.call_args_list
            self.assertEqual({call.args[2] for call in calls}, {'0123456789abcdef' * 2})
            self.assertEqual(sorted(call.kwargs['required'] for call in calls), [False, False, False, True, True])

    def test_concurrency_checks_result_and_requires_kernel_time(self):
        action = inputs.action(None, None, 'concurrency/mapreduce')
        input_digest = 14695981039346656037
        for b in bytes(range(256)) * 16:
            input_digest = ((input_digest ^ b) * 1099511628211) % 2**64
        expected = sum(n * n + 3 for n in range(256)) * (96 * 2**20 // 256)
        self.assertEqual(inputs.oracle(action, 'rust', f'{input_digest} {expected} 1234\n'.encode()), 96 * 2**20)
        for output in (f'{input_digest + 1} {expected} 1234\n', f'{input_digest} {expected + 1} 1234\n',
                       f'{input_digest} {expected}\n'):
            with self.assertRaisesRegex(ValueError, 'failed timed-checksum oracle'):
                inputs.oracle(action, 'rust', output.encode())

    def test_wide_ints_checks_stream_and_result(self):
        row = inputs.action(None, None, 'wide_ints/mulhash')
        stream, result = 13637911440367556603, 11900787461508787339
        self.assertEqual(inputs.oracle(row, 'native', f'{stream} {result} 1234\n'.encode()), 100_000_000)
        for output in (f'{stream ^ 1} {result} 1234\n', f'{stream} {result ^ 1} 1234\n'):
            with self.assertRaisesRegex(ValueError, 'failed timed-checksum oracle'):
                inputs.oracle(row, 'native', output.encode())

    def test_unicode_fold_checks_shared_input_and_lane_specific_result(self):
        row = inputs.action(None, None, 'unicode_text/fold')
        stream = b'6810792644751005300'
        folded, lowered = b'6215549572673459997', b'15367788043612215222'
        for lane, want, wrong in (('native', folded, lowered), ('go', folded, lowered),
                                  ('base', folded, lowered), ('rust', lowered, folded)):
            with self.subTest(lane=lane):
                self.assertEqual(inputs.oracle(row, lane, b' '.join((stream, want, b'1234\n'))), 200_000)
                for output in (b' '.join((stream, wrong, b'1234\n')), b' '.join((b'1', want, b'1234\n')),
                               b' '.join((stream, want)) + b'\n'):
                    with self.assertRaisesRegex(ValueError, 'failed timed-checksum oracle'):
                        inputs.oracle(row, lane, output)

    def test_math_fns_checks_input_and_both_rounded_sums(self):
        row = inputs.action(None, None, 'math_fns/trig')
        digest, sine, cosine = 2445140225569258427, -147251008, 7475909840
        for lane in ('native', 'c-handwritten', 'go', 'rust'):
            with self.subTest(lane=lane):
                output = f'{digest} {sine} {cosine} 1234\n'
                self.assertEqual(inputs.oracle(row, lane, output.encode()), 2 * 8192 * 2800)
                for bad in (f'{digest ^ 1} {sine} {cosine} 1234\n', f'{digest} {sine + 1} {cosine} 1234\n',
                            f'{digest} {sine} {cosine + 1} 1234\n', f'{digest} {sine} {cosine}\n'):
                    with self.assertRaisesRegex(ValueError, 'failed timed-checksum oracle'):
                        inputs.oracle(row, lane, bad.encode())

    def test_startup_has_separate_programs_and_checks_the_cli_input(self):
        rows = ['startup/hello', 'startup/cli']
        self.assertEqual(inputs.select(['startup'], False), rows)
        packages = {key: (path, name) for path, name, keys in inputs.packages() for key in keys}
        for key in rows:
            path, name = packages[key]
            self.assertEqual(path, inputs.BENCH / key / 'kova')
            self.assertEqual(inputs.PORT_ENV[name]['go']['GOAMD64'], 'v1')
            for lane in ('c-handwritten', 'go', 'rust'):
                self.assertEqual(inputs.reference_source(name, lane).parent, path.parent)
        self.assertEqual(inputs.action(None, None, rows[0])['argv'], [])
        with TemporaryDirectory() as d:
            cli = inputs.action(Path(d), None, rows[1])
            self.assertEqual(cli['argv'][:2], ['-l', '-w'])
            fixture = Path(cli['argv'][-1])
            self.assertEqual(fixture.stat().st_size, 4041)
            self.assertEqual(inputs.oracle(cli, 'native', b'lines=193 words=770\n'), 1)
            with self.assertRaisesRegex(ValueError, 'failed checksum oracle'):
                inputs.oracle(cli, 'native', b'lines=192 words=770\n')
            fixture.write_bytes(b'wrong input')
            with self.assertRaises(ValueError):
                inputs.action(Path(d), None, rows[1])

    def test_startup_reports_unavailable_rss_but_keeps_zero_fault_counts(self):
        report = startup_report('startup/hello', {
            'native': (1000, [(125, 100, 128, 22, 0)]),
            'musl': (2000, [(100, 80, 0, 5, 0), (110, 90, 24, 5, 0), (105, 85, 0, 5, 0)]),
        })
        self.assertIn('| C (static musl) | 105 / 110 | 85 / 90 | — / 24 | 5 / 5 | 0 / 0 |', report)

    def test_output_volume_discards_payload_and_checks_stderr(self):
        row = inputs.action(None, None, 'output_volume/print')
        argv = ['-c', 'echo payload; printf "%s\\n" "$1" >&2', 'sh', '12000000 6923735972753133104 123']
        cmd = inputs.runtime_argv(dict(row, argv=argv), '/bin/sh')
        ran = sp.run(cmd, capture_output=True, check=True)
        self.assertFalse(ran.stderr)
        self.assertEqual(inputs.oracle(row, 'native', ran.stdout), 12_000_000)
        with self.assertRaisesRegex(ValueError, 'failed timed-checksum oracle'):
            inputs.oracle(row, 'native', ran.stdout + b'unexpected diagnostic\n')

    def test_standalone_text_oracles(self):
        for name, output, work in (
            ('raytrace-main', b'200 112 5089453943324736248\n', 89_600),
            ('nbody-main', b'-0.169075164\n-0.169083134\n', 5_000_000),
            ('spectralnorm-main', b'1.274224153\n30417.857888383\n', 409_600_000),
        ):
            with self.subTest(name=name):
                row = inputs.action(None, None, name)
                self.assertEqual(inputs.oracle(row, 'native', output), work)
                with self.assertRaisesRegex(ValueError, 'failed checksum oracle'):
                    inputs.oracle(row, 'c-handwritten', output[:-1])

    def test_frontend_uses_one_frozen_corpus_and_validates_output_separately_from_times(self):
        with TemporaryDirectory() as d:
            action = inputs.action(Path(d), None, 'frontend')
            root, manifest = map(Path, action['argv'])
            paths = manifest.read_bytes().split(b'\0')
            self.assertEqual(len(paths), 5117)
            self.assertEqual(paths[-1], b'')
            self.assertEqual(paths[:-1], sorted(set(paths[:-1])))
            self.assertEqual(sum((root / name.decode()).stat().st_size for name in paths[:-1]), 12205750)
            zig_files = (inputs.BENCH / 'frontend/zig/sources.txt').read_text().splitlines()
            packed = {p.relative_to(root).as_posix() for p in root.rglob('*') if p.is_file()}
            self.assertEqual(packed, set(zig_files).union(os.fsdecode(p) for p in paths[:-1]))
            self.assertEqual(inputs.action(Path(d), None, 'frontend'), action)
        checked = action['expected'].encode()
        for lane in ('native', 'base', 'llvm-o2-release', 'zig'):
            self.assertEqual(inputs.oracle(action, lane, checked + b'wall_ns lex=1 parse=2 format=3 whole=7\n'),
                             action['work'])
        with self.assertRaisesRegex(ValueError, 'output differs'):
            inputs.oracle(action, 'native', checked.replace(b'output_bytes=11993982', b'output_bytes=11993981'))
        with self.assertRaisesRegex(ValueError, 'output differs'):
            inputs.oracle(action, 'zig', checked.replace(b'output_hash=1664', b'output_hash=2664'))
        with self.assertRaisesRegex(ValueError, 'invalid front-end phase'):
            inputs.oracle(action, 'native', checked)
        with self.assertRaisesRegex(ValueError, 'phases exceed'):
            inputs.oracle(action, 'native', checked + b'wall_ns lex=1 parse=2 format=3 whole=5\n')

    def test_alignment_checks_score_or_path_and_cells(self):
        self.assertEqual(inputs.select(['alignment'], False), ['alignment/trace', 'alignment/score'])
        for mode, checksum, cells in [('trace', 17163275108887095419, 159_996_000), ('score', 22187, 288_847_000)]:
            key = f'alignment/{mode}'
            action = inputs.action(None, None, key)
            self.assertEqual(action['argv'], [mode])
            self.assertNotIn(key, inputs.KERNELS)
            output = f'{checksum} {cells}\n'.encode()
            for lane in ('native', 'c-handwritten', 'go', 'rust'):
                self.assertEqual(inputs.oracle(action, lane, output), cells)
            for bad in (f'0 {cells}\n', f'{checksum} 0\n'):
                with self.assertRaises(ValueError):
                    inputs.oracle(action, 'native', bad.encode())

    def test_shortest_paths_share_an_oracle_and_only_hand_has_c(self):
        keys = ['shortest_paths/hand', 'shortest_paths/std']
        self.assertEqual(inputs.select(['shortest_paths'], False), keys)
        for key in keys:
            action = inputs.action(None, None, key)
            self.assertEqual(action['argv'], [key.split('/')[1]])
            self.assertEqual(set(action['excluded']), {'c-handwritten'} if key.endswith('/std') else set())
            self.assertEqual(inputs.oracle(action, 'native', b'16582095645835774060 1048288\n'), 1_048_288)
            for bad in (b'0 1048288\n', b'16582095645835774060 0\n'):
                with self.assertRaises(ValueError):
                    inputs.oracle(action, 'native', bad)

    def test_byte_hash_modes_share_a_package_and_check_only_the_checksum(self):
        keys = ['byte_hash/order', 'byte_hash/shifts']
        self.assertEqual([rows for _, name, rows in inputs.packages() if name == 'byte_hash'], [keys])
        self.assertEqual(inputs.select(['byte_hash'], False), keys)
        for key in keys:
            row = inputs.action(None, None, key)
            self.assertEqual(row['argv'], [key.split('/')[1]])
            for nanos in (0, 345678):
                output = f'12146181511007890542 {nanos}\n'.encode()
                self.assertEqual(inputs.oracle(row, 'native', output), 256_000_000)
            for bad in (b'12146181511007890543 0\n', b'12146181511007890542 0\nextra\n', b'12146181511007890542 0 0\n'):
                with self.assertRaises(ValueError):
                    inputs.oracle(row, 'c-handwritten', bad)

    def test_num_text_checks_both_sums_before_the_times(self):
        row = inputs.action(None, None, 'num_text/prices')
        self.assertEqual(row['argv'], ['prices'])
        self.assertEqual(inputs.oracle(row, 'native', b'1999477658804 16030704977772229106 230 64\n'), 4_000_000)
        for bad in (b'1999477658804 16030704977772229106\n', b'1999477658804 16030704977772229106 230\n',
                    b'1999477658804 16030704977772229107 230 64\n', b'1999477658804 230 64\n'):
            with self.assertRaises(ValueError):
                inputs.oracle(row, 'go', bad)

    def test_text_oracles_reject_one_fewer_step(self):
        for name, output in (
            ('nbody-main', b'-0.169075164\n-0.169083161\n'),
            # The norm on the first line has already converged at nine steps.
            ('spectralnorm-main', b'1.274224153\n11538.392158934\n'),
        ):
            with self.subTest(name=name), self.assertRaisesRegex(ValueError, 'failed checksum oracle'):
                inputs.oracle(inputs.action(None, None, name), 'base', output)

    def test_generated_log_is_made_once_and_checked_against_its_digest(self):
        with TemporaryDirectory() as d:
            out = Path(d)
            reference = out / 'reference.log'
            generate_log(reference, 50)
            want = inputs.digest(reference)
            path = inputs.generated_log(out, 50, want)
            self.assertEqual(path, out / 'inputs/access-50.log')
            path.write_bytes(b'drifted\n')
            with self.assertRaisesRegex(ValueError, 'differs from the recorded one'):
                inputs.generated_log(out, 50, want)
        log = inputs.STANDALONE_OUTPUTS['regex_logs-main']['log']
        self.assertEqual(inputs.STANDALONE_OUTPUTS['regex_logs-main']['work'], log['lines'])
        self.assertEqual(inputs.STANDALONE_OUTPUTS['regex_logs-main']['env'], {'REGEX_LOGS_WORKERS': '1'})

    def test_binary_oracle_keeps_bytes_in_log_and_digest_in_receipt(self):
        row = inputs.action(None, None, 'mandelbrot-main')
        self.assertRegex(row['expected_sha256'], r'^[0-9a-f]{64}$')
        image = b'P4\n7 1\n\xfe'
        row['expected_sha256'] = hashlib.sha256(image).hexdigest()

        def run(cmd, *, env, **kwargs):
            Path(env['SCORE_THREADS_LOG']).write_text('1\n')
            return board.sp.CompletedProcess(cmd, 0, image, b'')

        with (TemporaryDirectory() as d, mock.patch.object(board.sp, 'run', side_effect=run),
              mock.patch.object(board, 'uptime', return_value='load average: 1.0, 1.0, 1.0')):
            sample = board.sample(Path(d), row, 'native', {'exe': 'program'}, 'launcher', 'smoke', False)
            self.assertEqual(sample['work'], 3001**2)
            self.assertEqual(sample['stdout_sha256'], row['expected_sha256'])
            self.assertNotIn('stdout', sample)
            self.assertEqual(Path(d, 'smoke-native.stdout').read_bytes(), image)
        for bad in (image[:-1], image[:-1] + b'\x7e', image[:-1] + b'\xff', b'P4\n7 2\n\xfe'):
            with self.assertRaisesRegex(ValueError, 'failed checksum oracle'):
                inputs.oracle(row, 'base', bad)

    def test_standalone_ports_build_for_the_x86_64_baseline(self):
        with (TemporaryDirectory() as d, mock.patch.object(inputs, 'logged') as logged,
              mock.patch.object(inputs, 'binary'), mock.patch.object(inputs, 'verify_host')):
            for name in inputs.STANDALONE_PACKAGES:
                package = Path(d) / name
                package.mkdir()
                src = inputs.BENCH / inputs.package_dir(name)
                if name == 'frontend':
                    with mock.patch.object(inputs, 'frontend_fixture', return_value=(Path(d) / 'snapshot', None)):
                        inputs.zig_frontend(Path(d), package, src / 'zig')
                    self.assertIn('-Dcpu=baseline', logged.call_args.args[0])
                    self.assertIn('-Doptimize=ReleaseFast', logged.call_args.args[0])
                    continue
                if name in inputs.HANDWRITTEN:
                    inputs.handwritten(package, src / 'c', None)
                    cc = logged.call_args.args[0]
                    flags = ['--no-default-config', '-march=x86-64', '-std=gnu11', '-O2', '-ffp-contract=off']
                    self.assertEqual(cc[4:], flags if name.startswith('startup_') else [*flags, '-lm'])
                for lane, key, value in (('go', 'GOAMD64', 'v1'), ('rust', 'RUSTFLAGS', '-Ctarget-cpu=x86-64')):
                    inputs.port(package, src / lane, lane)
                    call = logged.call_args
                    self.assertEqual(call.kwargs['env'][key], value)
                    if lane == 'rust':
                        self.assertIn('--release', call.args[0])
                    spec = dict(source=src / lane, binary=name)
                    plan = board.build_cost.plan(lane, 'release', 'cold', name, spec, {}, package / f'build-{lane}')
                    self.assertEqual(plan['env'][key], value)

    def test_go_module_cache_is_shared_by_offline_runtime_and_build_ports(self):
        with (TemporaryDirectory() as d, mock.patch.object(inputs, 'logged') as logged,
              mock.patch.object(inputs, 'binary'), mock.patch.dict(os.environ, {'GOWORK': '/other/go.work',
                                                                               'GOPROXY': 'https://example.org'})):
            root = Path(d)
            modules = str(root / 'go-modules')
            package = root / 'unicode_text'
            package.mkdir()
            src = inputs.BENCH / 'unicode_text/go'
            with mock.patch.dict(os.environ, {'GOMODCACHE': modules}):
                inputs.port(package, src, 'go')
                plan = board.build_cost.plan('go', 'release', 'cold', 'unicode_text',
                                             dict(source=src, binary='program'), {}, root / 'build')
            for env in (logged.call_args.kwargs['env'], plan['env']):
                self.assertEqual(env['GOMODCACHE'], modules)
                self.assertEqual(env['GOPROXY'], 'off')
                self.assertEqual(env['GOWORK'], 'off')

    def test_changed_handwritten_port_is_not_built(self):
        with TemporaryDirectory() as d:
            root = Path(d)
            src = root / 'c'
            src.mkdir()
            (src / 'main.c').write_text('int main(void) { return 0; }\n')
            with self.assertRaises(inputs.NotComparable):
                inputs.handwritten(root / 'map', src, {})
            self.assertFalse((root / 'map/c-handwritten').exists())

    def test_quiet_main_cannot_replace_the_frozen_source(self):
        m = {'graphs': {'map-main': {'clang': {'capture': {'argv': ['/scratch/source/map']}}}},
             'files': {'graphs/map-main/clang/tree/source/map/main.kova': 'pinned'}}
        self.assertIsNone(inputs.require_frozen_source(m, 'map-main', {'src/main.kova': 'pinned'}))
        with self.assertRaisesRegex(ValueError, 'differs from frozen capture: main.kova'):
            inputs.require_frozen_source(m, 'map-main', {'src/main.kova': 'noop'})
        with self.assertRaisesRegex(ValueError, 'differs from frozen capture'):
            inputs.require_frozen_source(m, 'map-main', {'src/nested/main.kova': 'pinned'})

    def test_only_an_allowed_source_change_compares_against_the_capture(self):
        m = {'graphs': {'loc': {'clang': {'capture': {'argv': ['/scratch/source/loc']}}}},
             'files': {'graphs/loc/clang/tree/source/loc/src/main.kova': 'captured',
                       'graphs/loc/clang/tree/source/loc/src/count.kova': 'count'}}
        (allowed, reason), = [inputs.SOURCE_CHANGES['loc']]
        now = dict(allowed, **{'src/count.kova': 'count'})
        self.assertEqual(inputs.require_frozen_source(m, 'loc', now),
                         f'source changed since capture: src/main.kova ({reason})')
        # The allowance names a file and its content: another file, or the allowed one edited again, refuses.
        for drift in [dict(now, **{'src/count.kova': 'edited'}), dict(now, **{'src/main.kova': 'edited again'}),
                      dict(now, **{'src/new.kova': 'added'})]:
            with self.assertRaisesRegex(ValueError, r'^loc: Kova application differs from frozen capture: src/\w+\.kova$'):
                inputs.require_frozen_source(m, 'loc', drift)
        # Another package's drift still refuses, even in the allowed file's path.
        m['graphs']['lox'] = m['graphs'].pop('loc')
        m['files'] = {p.replace('/loc/', '/lox/', 1): sha for p, sha in m['files'].items()}
        with self.assertRaisesRegex(ValueError, 'lox: Kova application differs from frozen capture: src/main.kova'):
            inputs.require_frozen_source(m, 'lox', now)

    def test_checkout_sources_match_the_capture_or_an_allowed_change(self):
        # An edit to a frozen workload's Kova source fails here, not at the next full scoreboard run: against the
        # in-tree copy everywhere, against the archive for the rest where it is present.
        oracle = json.loads((inputs.ORACLE / 'manifest.json').read_text())
        archive = inputs.frozen_archive(required=False)
        m = json.loads(sp.check_output(['tar', '-I', 'zstd', '-xOf', archive, 'final/manifest.json'])) if archive else None
        for src, _, keys in [*inputs.packages(), (inputs.BENCH / 'llm_server/kova', None, ['llm_server'])]:
            if keys[0] in inputs.STANDALONE_OUTPUTS:
                continue
            key = inputs.action_key(keys[0])
            manifest = oracle if key in oracle['actions'] or key in oracle['graphs'] else m
            if manifest is None:
                continue
            graph = manifest['actions'][key]['graph'] if key in manifest['actions'] else key
            with self.subTest(graph=graph, in_tree=manifest is oracle):
                inputs.require_frozen_source(manifest, graph, inputs.file_hashes(src, '*.kova'))

    def test_in_tree_oracle_holds_its_files(self):
        m = json.loads((inputs.ORACLE / 'manifest.json').read_text())
        self.assertTrue(inputs.in_tree(m))
        # Copied from the archive the checkout pins: a new capture fails here without it, until --write-oracle.
        self.assertEqual(m['archive_sha256'], (inputs.FROZEN / 'final-c.tar.zst.sha256').read_text().split()[0])
        self.assertEqual(sorted(m['actions']),
                         sorted({*map(inputs.action_key, inputs.oracle_rows()), *inputs.LOX_DIAGNOSTICS}))
        found = {'oracle/' + p.relative_to(inputs.ORACLE).as_posix(): p for p in inputs.ORACLE.rglob('*')
                 if p.name != 'manifest.json' or p.parent != inputs.ORACLE}
        self.assertEqual({name: inputs.digest(p) for name, p in found.items() if p.is_file() and not p.is_symlink()},
                         m['files'])
        made = tuple(p + '/' for p in m['made'])
        self.assertEqual({name: os.readlink(p) for name, p in found.items() if p.is_symlink()},
                         {name: target for name, target in m['links'].items() if not name.startswith(made)})

    def test_in_tree_oracle_is_the_archives(self):
        archive = inputs.frozen_archive(required=False)
        if archive is None:
            self.skipTest('frozen C reference not present')
        m = json.loads(sp.check_output(['tar', '-I', 'zstd', '-xOf', archive, 'final/manifest.json']))
        sha = (inputs.FROZEN / 'final-c.tar.zst.sha256').read_text().split()[0]
        self.assertEqual(json.loads((inputs.ORACLE / 'manifest.json').read_text()), inputs.oracle_manifest(m, sha))

    def test_json_main_remains_comparable_after_result_spelling_change(self):
        files = {f'graphs/json-main/clang/tree/source/json/{name}.kova': 'captured'
                 for name in ('json', 'main', 'parse', 'write')}
        m = {'graphs': {'json-main': {'clang': {'capture': {'argv': ['/scratch/source/json']}}}},
             'files': files}
        current = inputs.file_hashes(inputs.ROOT / 'bench/json/kova', '*.kova')
        self.assertIn('result spelling', inputs.require_frozen_source(m, 'json-main', current))

    def test_packaged_sources_remain_comparable_after_result_spelling_change(self):
        for graph, path in [('lox', 'src/main.kova'), ('llm_server', 'src/proxy.test.kova')]:
            with self.subTest(graph=graph):
                m = {'graphs': {graph: {'clang': {'capture': {'argv': [f'/scratch/source/{graph}']}}}},
                     'files': {f'graphs/{graph}/clang/tree/source/{graph}/{path}': 'captured'}}
                current = {path: inputs.digest(inputs.BENCH / graph / 'kova' / path)}
                self.assertIn('result spelling', inputs.require_frozen_source(m, graph, current))

    def test_lox_parser_drift_must_keep_the_eager_diagnostic_clone(self):
        path = 'src/parser.kova'
        m = {'graphs': {'lox': {'clang': {'capture': {'argv': ['/scratch/source/lox']}}}},
             'files': {'graphs/lox/clang/tree/source/lox/' + path:
                       '08e32ed40aac44d26d97e9dba2813f6554d6e1a41741338e8536b49342617b6b'}}
        # Moving the clone into the EOF branch changes heap work without changing stderr.
        lazy_clone = 'f66fdd9e5ea8af8ca8f50c9d343c09739f686f33d8f7cd1c44b533b2a9821574'
        with self.assertRaisesRegex(ValueError, r'differs from frozen capture: src/parser\.kova$'):
            inputs.require_frozen_source(m, 'lox', {path: lazy_clone})
        current = {path: inputs.digest(inputs.BENCH / 'lox/kova' / path)}
        self.assertIn('src/parser.kova', inputs.require_frozen_source(m, 'lox', current))

    def test_strict_perf(self):
        with TemporaryDirectory() as d:
            path = Path(d) / 'sample.perf'
            valid = '2179;;cycles:u;500;100.00\n0;;branch-misses:u;500;100.00\n333;;instructions:u;500;100.00\n'
            events = ('cycles:u', 'branch-misses:u', 'instructions:u')
            path.write_text(valid)
            self.assertEqual(board.counts(path, events), dict(zip(events, (2179, 0, 333))))
            for changed in (valid.replace('2179', '<not counted>'), valid.replace('100.00', '98.00'),
                            valid.replace('instructions:u', 'unrelated'), valid + valid):
                path.write_text(changed)
                with self.assertRaises(ValueError):
                    board.counts(path, events)

    def test_frame_access_is_not_a_spill_or_an_address(self):
        self.assertEqual(classify('lea rax,[rbp-0x20]', set()).frame, 0)
        self.assertEqual(classify('mov rax,QWORD PTR [rsp+0x10]', set()).frame, 1)
        self.assertEqual(classify('mov rax,QWORD PTR [rbp+rax*8-0x20]', set()).reloads, 0)
        body = dict(symbol='example', slots=[dict(offset=-8, bytes=8)],
                    blocks=[dict(id=0, start=0, end=2, weight=8), dict(id=1, start=2, end=3, weight=1)])
        result = count_body(body, 3, [(0, 1, 'mov rax,QWORD PTR [rbp-0x8]'),
                                     (1, 1, 'mov QWORD PTR [rbp-0x20],rax'),
                                     (2, 1, 'mov QWORD PTR [rbp-0x30],rax')])
        self.assertEqual(result['loop']['reloads'], 8)
        self.assertEqual(result['loop']['stores'], 0)
        self.assertEqual(result['loop']['frame'], 2)

    def test_partial_or_failed_lane_is_not_scored(self):
        a = dict(series=1, round=0, lane='native', work=2, variable_work=True, **{'cycles:u': 100})
        result = dict(samples=[dict(a, series=0), a], spread=[{}, {}], errors={})
        self.assertEqual(board.median_metric(result, 'native', 1, 'cycles:u'), 50)
        self.assertIsNone(board.median_metric(result, 'native', 2, 'cycles:u'))
        # A row timed for fewer rounds than the run (--full's long rows) records its own.
        self.assertEqual(board.median_metric(dict(result, reps=1), 'native', 3, 'cycles:u'), 50)
        self.assertEqual({k: inputs.long_row(k)[1] for k in inputs.select(None, True) if inputs.long_row(k)},
                         {**{f'lox/{name}/full': 2 for name in inputs.LOX_INPUTS}, 'loc/200000': 1})
        self.assertEqual(inputs.rounds_note({'lox/fib/full': dict(reps=2), 'loc/200000': dict(reps=1),
                                             'sort-main': dict(reps=3), 'map-main': {}}, 3),
                         " (2 for Lox's full inputs, 1 for `loc/200000`)")
        result['errors']['native'] = 'bad oracle'
        self.assertIsNone(board.median_metric(result, 'native', 1, 'cycles:u'))

    def test_receipt_diff_requires_comparable_mode_and_fixture(self):
        samples = [{'series': 0, 'round': 0, 'lane': 'native', 'cycles:u': 100, 'cpu_us': 90, 'max_rss_kib': 400}]
        old = dict(mode='shared', config={'reps': 1},
                   prepare=dict(rows={'r': dict(input_sha256='abc', argv=['old/path'])},
                                frozen={'manifest': 'xyz', 'archive': 'abc'}, tools={'cpu': 'example CPU'}),
                   results={'r': dict(samples=samples, spread=[{}], errors={})})
        new = deepcopy(old)
        old['prepare']['tools']['cpu'] += '\nBogoMIPS: 4800.00'
        self.assertEqual(board.diff(old, new, 'r', ['native']), [('r', 'native', '+0.00%', '+0.00%', '+0.00%')])
        new['prepare']['rows']['r']['argv'] = ['new/path']
        new['results']['r']['samples'][0].update({'cycles:u': 105, 'cpu_us': 81, 'max_rss_kib': 500})
        # The in-tree copy of the same capture reads the same fixture.
        new['prepare']['frozen']['manifest'] = 'in-tree'
        self.assertEqual(board.diff(old, new, 'r', ['native']), [('r', 'native', '-10.00%', '+25.00%', '+5.00%')])
        new['prepare']['frozen']['archive'] = 'other'
        self.assertEqual(board.diff(old, new, 'r', ['native'])[0][2], 'different mode, fixture or CPU configuration')
        new['prepare']['frozen']['archive'] = 'abc'
        new['mode'] = 'quiet'
        self.assertEqual(board.diff(old, new, 'r', ['native']),
                         [('r', '—', 'different mode, fixture or CPU configuration', '—', '—')])

    def test_standalone_receipt_comparison_ignores_other_packages_frozen_inputs(self):
        key = 'byte_hash/shifts'
        sample = dict(series=0, round=0, lane='native', cpu_us=100)
        old = dict(mode='shared', config={'reps': 1},
                   prepare=dict(rows={key: inputs.action(None, None, key)}, frozen=None, tools={'cpu': 'same'}),
                   results={key: dict(samples=[sample], spread=[{}], errors={})})
        mixed = deepcopy(old)
        mixed['prepare']['frozen'] = {'archive': 'used by another package'}
        self.assertEqual(board.diff(old, mixed, key, ['native'])[0][2], '+0.00%')

    def test_paired_cpu_weights_programs_once(self):
        # Hash: sqrt(1 * 6.25) = 2.5. With sort unchanged and frontend at 3.2: cbrt(2.5 * 1 * 3.2) = 2.
        prep = dict(git='abc', rows={}, packages={}, build_rows={})
        results = {}
        for key, cpu in [('byte_hash/order', 100), ('byte_hash/shifts', 625), ('sort-main', 100), ('frontend', 320)]:
            name = key.split('/')[0].removesuffix('-main')
            prep['rows'][key] = dict(package=name, kind=inputs.STANDALONE_OUTPUTS.get(key, {}).get('kind', 'quiet'))
            prep['packages'][name] = dict(errors={}, excluded={}, lanes={'native': {}, 'base': {}},
                                          cached={}, live={}, drift={})
            base = dict(series=0, round=0, lane='base', cpu_us=100, max_rss_kib=1, wall_ns=1, work=1,
                        **dict.fromkeys(board.EVENTS, 1))
            if key == 'frontend':
                base['phase_ns'] = dict(lex=1_000_000, parse=2_000_000, format=1_000_000, whole=5_000_000)
            results[key] = dict(samples=[base, dict(base, lane='native', cpu_us=cpu)], spread=[{}],
                                checks={}, errors={}, excluded={})
        data = dict(config=dict(reps=1, build_reps=1, full=False, smoke=False, pair='base'),
                    prepare=prep, results=results, mode='pair')
        report = board.report(data, None)
        self.assertIn('Release runtime CPU: **+100.00%** (scoreboard programs: 3)', report)
        self.assertEqual(report.count('### frontend\n'), 1)
        self.assertIn('| base | 1.00 | 2.00 | 1.00 | 5.00 |', report)
        results['byte_hash/shifts']['errors']['native'] = 'bad oracle'
        self.assertNotIn('Release runtime CPU:', board.report(data, None))

    def test_resource_fields_and_headline_ratios(self):
        with TemporaryDirectory() as d:
            path = Path(d) / 'sample.usage'
            path.write_text('9000000 2500 3500 200\n')
            usage = board.usage_counts(path)
            self.assertEqual(usage, dict(wall_ns=9_000_000, user_us=2500, sys_us=3500, cpu_us=6000, max_rss_kib=200))
            path.write_text('0 2500 3500 200\n')
            with self.assertRaises(ValueError):
                board.usage_counts(path)
        usage.update({'cycles:u': 100, 'instructions:u': 90, 'branch-misses:u': 0})
        native = dict(usage, lane='native', round=0, series=0, work=1)
        clang = dict(native, lane='clang', cpu_us=4000, max_rss_kib=400, wall_ns=3_000_000)
        spread = {'native': {'cycles:u': .06, 'instructions:u': 0}, 'clang': {'cycles:u': .07, 'instructions:u': 0}}
        r = dict(samples=[native, clang], spread=[spread], errors={}, excluded={},
                 checks={'clang': {'peak_threads_observed': 4}})
        go = {k: v * 2 for k, v in native.items() if k in references.RUNTIME_FIELDS}
        prep = dict(git='abc', rows={'r': {'package': 'p', 'kind': 'quiet'}}, build_rows={},
                    packages={'p': dict(errors={}, excluded={}, lanes={'native': {}, 'clang': {}},
                                        cached={'go': {'r': dict(date='2026-12-01T00:32:58+08:00', samples=[go])}},
                                        live={'rust': 'key changed: toolchain'},
                                        drift={'r': dict(date='2026-12-01T00:32:58+08:00',
                                                         samples=[dict(clang, cpu_us=2000)])})})
        conf = dict(reps=1, build_reps=1, full=False, smoke=False)
        report = board.report(dict(config=conf, prepare=prep, results={'r': r}, mode='shared'), None)
        self.assertIn('| Kova via C | pass | 1 | 4 | 4.000 [4.000, 4.000] | 1.500× | '
                      '400.000 [400.000, 400.000] | 0.500× | 0.003 [0.003, 0.003] | 3.000× |', report)
        self.assertIn('| go (cached 2026-12-01) | pass | 1 | — | 12.000 [12.000, 12.000] | 0.500× |', report)
        self.assertIn('| p | runtime | rust | key changed: toolchain |', report)
        self.assertIn('Spread over 5% (flagged): r native, r Kova via C.', report)
        self.assertIn('| r | **2.000×** | 2026-12-01 |', report)
        self.assertIn('**6.0%**', report)
        # A row with cached lanes and no cached Kova via C run says its drift is unknown; one without cached lanes
        # has no drift row.
        prep['packages']['p']['drift'] = {}
        report = board.report(dict(config=conf, prepare=prep, results={'r': r}, mode='shared'), None)
        self.assertIn('| r | **unknown**: no cached Kova via C run | — |', report)
        prep['packages']['p'].update(cached={}, drift={'r': dict(date='2026-12-01', samples=[clang])})
        report = board.report(dict(config=conf, prepare=prep, results={'r': r}, mode='shared'), None)
        self.assertNotIn('Host drift', report)
        self.assertLess(report.index('Headline'), report.index('Instruments'))
        # A refused row (no lane built: source differs from the frozen capture, cached lanes still read) and a row
        # whose native build failed don't stop the rest of the report.
        refused = 'loc: Kova application differs from frozen capture: src/main.kova'
        prep['rows'].update(loc={'package': 'loc', 'kind': 'loc'}, n={'package': 'n', 'kind': 'quiet'})
        prep['packages'].update(
            loc=dict(errors={'source': refused}, excluded={}, lanes={}, live={}, drift={},
                     cached={'go': {'loc': dict(date='2026-12-01', samples=[go])}}),
            n=dict(errors={'native': 'build failed'}, excluded={}, lanes={'clang': {}}, cached={}, live={}, drift={}))
        prep['packages']['p']['lanes'][inputs.UNCHECKED_LANE] = {}
        r['errors'][inputs.UNCHECKED_LANE] = 'output failed checksum oracle'
        empty = dict(samples=[], checks={}, errors={}, excluded={})
        report = board.report(dict(config=conf, prepare=prep, results={'loc': empty, 'n': r, 'r': r},
                                   mode='shared'), None)
        self.assertIn(f'### loc\n\nrefused: source: {refused}\n\n### n', report)
        self.assertIn(f'| loc | source | {refused} |', report)
        self.assertIn('| n | native | build failed |', report)
        self.assertIn('| r | Kova checks off | output failed checksum oracle |', report)
        self.assertIn('| Kova checks off | — | 0 |', report)
        self.assertIn('| Kova via C | pass | 1 | 4 | 4.000 [4.000, 4.000] | — |', report)
        self.assertIn('### r', report)
        # An allowed drift runs and labels the row beside its ratios.
        prep['packages']['p']['source_changed'] = 'source changed since capture: src/main.kova (why)'
        report = board.report(dict(config=conf, prepare=prep, results={'r': r}, mode='shared'), None)
        self.assertIn('### r\n\nsource changed since capture: src/main.kova (why)\n\n| Lane |', report)
        self.assertIn('| r (source edited after its Kova via C capture) | native |', report)
        # Host memory per row series: a fragmented chunk is flagged near the top; smoke has no section.
        start = dict(time=0, free_2m={'Normal': 0}, compact_stall=0, compact_fail=0, thp_fault_alloc=0,
                     thp_fault_fallback=0)
        r['series'] = [dict(series=0, memory_start=start, memory_end=dict(start, time=1, compact_stall=9))]
        report = board.report(dict(config=conf, prepare=prep, results={'r': r}, mode='shared'), None)
        self.assertLess(report.index('**Fragmented host: 1 of 1 chunks**'), report.index('Headline'))
        self.assertIn('| r | 1.0 | 9 | 0 | 0 | 0 |', report)
        report = board.report(dict(config=dict(conf, smoke=True), prepare=prep, results={'r': r}, mode='smoke'), None)
        self.assertNotIn('Host memory', report)
        self.assertEqual(board.values([dict(native, variable_work=True, work=2)], 'max_rss_kib'), [200])
        self.assertEqual(board.values([dict(native, variable_work=True, work=2)], 'cpu_us'), [3000])

    def test_default_reads_cached_ports_and_times_clang_and_matched_live(self):
        tools = dict(cpu='Model name: Example CPU', ldd='glibc', clang='clang', go='go', rustc='rustc')
        key = lambda lane, **kw: references.runtime_key(lane, dict(tools, **kw), 'm', board.reference_info('sort', lane))
        entry = lambda key: dict(key=key, rows={'sort-main': dict(date='2026-12-01', samples=[])})
        cache = dict(runtime={'sort': {'clang': entry(key('clang')), 'c-handwritten': entry(key('c-handwritten')),
                                       'go': entry(key('go', go='older')), 'matched': entry({}),
                                       'native': entry(key('clang')), inputs.UNCHECKED_LANE: entry(key('clang'))}}, build={})
        conf = dict(pair=None, full=False)
        wanted, refs = board.runtime_references('sort', ['sort-main'], conf, tools, 'm', cache)
        self.assertEqual(wanted, ['clang', 'matched', 'go', 'rust'])
        self.assertEqual(list(refs['cached']), ['c-handwritten'])
        self.assertEqual(refs['live'], {'go': 'key changed: toolchain', 'rust': 'not cached'})
        self.assertEqual(list(refs['drift']), ['sort-main'])
        self.assertNotIn('matched', refs['keys'])
        # --full and --pair read nothing; --full leaves matched C out. A missing Clang entry leaves the drift gauge
        # empty and says so.
        self.assertEqual(board.runtime_references('sort', ['sort-main'], conf, tools, 'm', None)[0],
                         ['clang', 'c-handwritten', 'matched', 'go', 'rust'])
        self.assertEqual(board.runtime_references('sort', ['sort-main'], dict(conf, full=True), tools, 'm', None)[0],
                         ['clang', 'c-handwritten', 'go', 'rust'])
        self.assertEqual(board.runtime_references('sort', ['sort-main'], dict(pair='base'), tools, 'm', cache)[0], [])
        del cache['runtime']['sort']['clang']
        refs = board.runtime_references('sort', ['sort-main'], conf, tools, 'm', cache)[1]
        self.assertEqual((refs['drift'], refs['live']['clang']), ({}, 'not cached; no drift gauge'))

    def test_timing_session_child_gets_the_signals_sent_to_bench(self):
        # The child stands in for heavy.sh: a SIGTERM to bench reaches it, and its status comes back.
        before = board.signal.getsignal(board.signal.SIGTERM)
        child = 'trap "exit 143" TERM; sleep 0.2; kill -TERM $PPID; while :; do sleep 0.01; done'
        self.assertEqual(board.wait_for(['bash', '-c', child]), 143)
        self.assertEqual(board.signal.getsignal(board.signal.SIGTERM), before)
        self.assertEqual(board.wait_for(['bash', '-c', 'kill -KILL $$']), 137)

    def test_pair_matches_round_not_start_order(self):
        rounds = [(100, 102), (100, 97), (100, 100), (100, 104), (100, 95)]
        samples = [dict(series=0, round=i, lane=lane, cpu_us=pair[lane], **{'cycles:u': 3 * pair[lane]})
                   for i, (base, native) in enumerate(rounds)
                   for pair in [dict(base=base, native=native)]
                   for lane in board.pair(['native', 'base'], i)]
        r = dict(samples=samples, spread=[{}], errors={})
        self.assertEqual([s['lane'] for s in samples[:4]], ['native', 'base', 'base', 'native'])
        self.assertEqual(board.paired_deltas(r, 5, 'cycles:u'), [6, -9, 0, 12, -15])
        self.assertEqual(board.paired_deltas(r, 5, 'cpu_us'), [2, -3, 0, 4, -5])
        r['errors']['base'] = 'oracle'
        self.assertEqual(board.paired_deltas(r, 5, 'cpu_us'), [])

    def test_shared_timing_admits_per_step_and_quiet_once(self):
        # Shared timing scopes expire after ten minutes; exclusive sessions cover the whole run.
        prep = dict(rows={'a': dict(package='p'), 'b': dict(package='p')}, packages={'p': dict(errors=[], live=[])},
                    build_rows={'x': dict(errors=[], live=[])})
        for quiet in (False, True):
            conf = dict(smoke=False, quiet=quiet, full=False, pair=None, burst=False, reps=3, build_reps=2)
            with TemporaryDirectory() as tmp, mock.patch.object(board.sp, 'run') as run, \
                    mock.patch.object(board, 'measure') as rows, mock.patch.object(board, 'report', return_value=''), \
                    mock.patch.object(board.build_cost, 'lanes', return_value=['native']), \
                    mock.patch.object(board.build_cost, 'measure', return_value=dict(samples=[])) as builds, \
                    redirect_stdout(io.StringIO()):
                run.return_value.returncode = 0
                out = Path(tmp)
                board.save(out / 'prepare.json', prep)
                board.run_timing(out, conf, None)
                gates = [c.args[0][:4] for c in run.call_args_list]
                steps = [[c.args[0][6], *c.args[0][8:]] for c in run.call_args_list]
            if quiet:
                self.assertEqual((gates, rows.call_count, builds.call_count), ([], 2, 4))
            else:
                self.assertEqual(gates, [[board.HEAVY, 'measure', '--', sys.executable]] * 6)
                self.assertEqual(steps[:3], [['_measure', 'a', '0'], ['_measure', 'b', '0'],
                                             ['_build', 'x', 'dev', '1', '0']])
                self.assertEqual((rows.call_count, builds.call_count), (0, 0))

    def test_fragmented_chunk_is_flagged_and_stops_required_timing(self):
        def snapshot(t, events):
            return dict(time=t, free_2m={'Normal': 0}, compact_stall=events, compact_fail=events, thp_fault_alloc=0,
                        thp_fault_fallback=events)

        def measure(out, key, conf, prep, series):
            record = dict(series=series, memory_start=snapshot(0, 0), memory_end=snapshot(1, 60))
            board.save(out / 'runs' / key / 'result.json', dict(samples=[], checks={}, errors={}, excluded={},
                                                                series=[record]))

        prep = dict(rows={'a': dict(package='p'), 'b': dict(package='p')}, packages={'p': dict(errors=[], live=[])},
                    build_rows={})
        for mode, measured, code in (('auto', 2, 0), ('1', 1, 1)):
            conf = dict(smoke=False, quiet=True, full=False, pair=None, burst=False, reps=3, build_reps=1,
                        bench_mode=mode)
            with (self.subTest(mode=mode), TemporaryDirectory() as tmp,
                  mock.patch.object(board, 'measure', side_effect=measure) as rows,
                  mock.patch.object(board, 'report', return_value='') as report,
                  redirect_stdout(io.StringIO()), mock.patch.object(sys, 'stderr', new=io.StringIO()) as stderr):
                out = Path(tmp)
                (out / 'runs' / 'a').mkdir(parents=True)
                (out / 'runs' / 'b').mkdir(parents=True)
                board.save(out / 'prepare.json', prep)
                self.assertEqual(board.run_timing(out, conf, None), code)
            self.assertEqual(rows.call_count, measured)
            data = report.call_args.args[0]
            self.assertEqual([label for label, _ in board.chunks(data)], ['a', 'b'][:measured])
            self.assertEqual('a: host memory is fragmented' in stderr.getvalue(), mode == '1')
        data['build_results'] = {'x': {'dev': {'1': [{}, {}]}}}
        data['results']['a']['series'].append(dict(series=1))
        self.assertEqual([label for label, _ in board.chunks(data)],
                         ['a', 'a (repeat)', 'x build dev K=1 round 1', 'x build dev K=1 round 2'])

    def test_seed_evidence(self):
        with TemporaryDirectory() as d:
            p = Path(d) / 'run'
            seed = bytes.fromhex('0123456789abcdef')
            for data, okay in ((seed, True), (b'', False), (seed * 2, False), (b'12345678', False)):
                p.with_suffix('.seed').write_bytes(data)
                if okay:
                    self.assertEqual(inputs.verify_seed({'seed': seed.hex()}, p), 1)
                else:
                    with self.assertRaises(ValueError):
                        inputs.verify_seed({'seed': seed.hex()}, p)


if __name__ == '__main__':
    unittest.main()
