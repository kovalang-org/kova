"""The headline run: its rows, lanes and admission, and HEADLINE.md rendered from a small receipt."""

from contextlib import redirect_stderr, redirect_stdout
from copy import deepcopy
import gzip
import io
import json
from pathlib import Path
import random
import sys
from tempfile import TemporaryDirectory
from types import SimpleNamespace
import unittest
from unittest import mock

import bench as board
import common
import headline_summary as headline
from results_summary import BENCH, read_receipt


def setUpModule():
    # The shared host's timing tool, wherever the tests run.
    unittest.enterModuleContext(mock.patch.object(board, 'SHARED_HOST', True))
    # An x86-64 Linux machine with every toolchain, wherever the tests run.
    unittest.enterModuleContext(mock.patch.object(board, 'platform', SimpleNamespace(
        system=lambda: 'Linux', machine=lambda: 'x86_64')))
    unittest.enterModuleContext(mock.patch.object(board, 'shutil', SimpleNamespace(which=lambda tool: f'/usr/bin/{tool}')))

FLAGS = ['--no-default-config', '-march=x86-64', '-std=gnu11', '-O2', '-ffp-contract=off', '-lm']
# CPU ms per round: Kova is 10-12% slower than C on nbody and level on sort; level with Rust; faster than Go on
# nbody and slower on sort. Peak memory in KiB: every nbody program stays under 4 MiB.
CPU = {'nbody-main': dict(native=[1100, 1120, 1110], **{'c-handwritten': [1000] * 3}, rust=[1120, 1100, 1110],
                          go=[2000] * 3),
       'sort-main': dict(native=[990, 1010, 1000], **{'c-handwritten': [1000] * 3}, rust=[1000] * 3, go=[900] * 3)}
RSS = {'nbody-main': dict(native=2200, **{'c-handwritten': 2100}, rust=2300, go=3000),
       'sort-main': dict(native=129000, **{'c-handwritten': 118000}, rust=119000, go=260000)}


def snapshot(free, t=0):
    return dict(time=t, free_2m={'Normal': free}, compact_stall=0, compact_fail=0, thp_fault_alloc=0,
                thp_fault_fallback=0)


def receipt():
    def lanes(standalone):
        env = dict(RUSTFLAGS='-Ctarget-cpu=x86-64', GOAMD64='v1') if standalone else {}
        return {'native': dict(build=['<run>/kova', 'build', '--release']),
                'c-handwritten': dict(build=['clang', '-o', '<run>/program', '<checkout>/main.c',
                                             *FLAGS]),
                'rust': dict(build=['cargo', 'build', '--release'], build_env=env),
                'go': dict(build=['go', 'build'], build_env=env)}

    def result(key):
        samples = [dict(lane=lane, series=0, round=i, cpu_us=cpu, wall_ns=cpu * 1000,
                        sys_us=cpu // 5 if lane == 'native' else 0,
                        user_us=cpu - (cpu // 5 if lane == 'native' else 0), max_rss_kib=RSS[key][lane])
                   for lane, rounds in CPU[key].items() for i, cpu in enumerate(r * 1000 for r in rounds)]
        series = [dict(series=0, load_start='up 1 day, load average: 1.00', memory_start=snapshot(100),
                       load_end='12:00 up 1 day, load average: 2.00, 1.50, 1.00', memory_end=snapshot(90, 1))]
        return dict(samples=samples, checks={lane: {} for lane in headline.LANES}, errors={}, excluded={},
                    series=series, spread=[{}])

    tools = dict(kernel='Linux 7.2.13 #1 SMP x86_64 GNU/Linux', cpu='Model name: Example CPU', clang='clang 21',
                 rustc='rustc 1.98', go='go 1.26', zig='0.17.1', ldd='glibc 2.42', measurement_cpu=5,
                 cpu_policy=dict(scaling_governor='powersave'))
    prep = dict(git='abc123', tools=tools, kova_revision=['4ce910cc4faf9f25', 'ReleaseFast'],
                rows={'nbody-main': dict(package='nbody'), 'sort-main': dict(package='sort')},
                packages={'nbody': dict(lanes=lanes(True), errors={}, excluded={}),
                          'sort': dict(lanes=lanes(False), errors={}, excluded={})},
                system_reference=dict(date='2026-12-08T10:00:00+08:00', git='bb3ab088745d', host='Example CPU',
                                      shares={'nbody-main': {'native': [.15, .19]}, 'sort-main': {'native': [.04, .05]}}))
    return dict(schema=3, date='2026-12-09T20:00:00+08:00', mode='headline', prepare=prep,
                config=dict(reps=3, smoke=False, headline=True, hold_tests=True),
                host=dict(load='load average: 1.00, 1.00, 1.00', memory=snapshot(100), affinity=[5], isolated=True),
                results={key: result(key) for key in CPU})


class HeadlineTest(unittest.TestCase):
    def test_rows_are_the_single_input_workloads_with_a_handwritten_c_port(self):
        self.assertEqual(headline.ROWS, ('sort-main', 'map-main', 'lru-main', 'trees-main', 'sieve-main',
                                         'raytrace-main', 'nbody-main', 'spectralnorm-main', 'mandelbrot-main'))

    def test_lanes_keep_the_settings_the_page_states(self):
        # HEADLINE.md states that the Kova programs keep the release defaults (checks on, speed, baseline CPU) and
        # that the Rust ports use Cargo's release profile and no unsafe code.
        for key in headline.ROWS:
            name = key.removesuffix('-main')
            manifest = (BENCH / name / 'kova/kova.toml').read_text()
            with self.subTest(key=key):
                self.assertNotRegex(manifest, r'(?m)^\s*(checks|optimize|min_cpu)\s*=')
                self.assertNotIn('[profile', (BENCH / name / 'rust/Cargo.toml').read_text())
                for source in (BENCH / name / 'rust').rglob('*.rs'):
                    self.assertNotRegex(source.read_text(), r'\bunsafe\b')
                blood = (BENCH / name / 'blood/main.blood').read_text()
                self.assertNotIn('@overflow(wrap)', blood)
                self.assertTrue((BENCH / name / 'blood/package.blood').is_file())
                # libstdc++'s assertions stay off, as the page says.
                self.assertNotIn('_GLIBCXX', (BENCH / name / 'cpp/main.cpp').read_text())
                # Zig's checks stay on: no file turns them off, and the program allocates from smp_allocator, not
                # the leak-checking allocator a safe build hands main.
                zig = (BENCH / name / 'zig-port/src/main.zig').read_text()
                self.assertNotIn('@setRuntimeSafety', zig)
                self.assertNotIn('init.gpa', zig)
                if 'gpa' in zig:
                    self.assertIn('std.heap.smp_allocator', zig)

    def test_figures_rows_and_host(self):
        text = headline.render(receipt())
        self.assertIn('on all 2 single-input workloads with a hand-written C port: `nbody-main`, `sort-main`. '
                      'Every table uses this set, chosen by which ports exist, not by any result.', text)
        self.assertIn('Wall time, CPU time (user plus system)', text)
        # Each cell: the median and its ratio to Kova's, Kova 1×; the lowest value of a row bold, ties included; the
        # last row the geometric mean of each lane's ratios, the lowest bold. Go's 1.80× and 0.90× give 1.27×.
        self.assertIn('| Workload | Kova | C | Rust | Go |\n| --- | --- | --- | --- | --- |\n'
                      '| `nbody` | 1,110 ms<br>(1×) | **1,000 ms**<br>(0.90×) | 1,110 ms<br>(1.00×) | 2,000 ms<br>(1.80×) |\n'
                      '| `sort` | 1,000 ms<br>(1×) | 1,000 ms<br>(1.00×) | 1,000 ms<br>(1.00×) | **900 ms**<br>(0.90×) |\n'
                      '| Geometric mean | 1× | **0.95×** | 1.00× | 1.27× |', text)
        self.assertIn('Lower is better', text)
        self.assertIn('Differences under 2% are within the spread between rounds', text)
        # One workload under 4 MiB keeps its own row.
        self.assertIn('| `nbody` | 2.15 MiB<br>(1×) | **2.05 MiB**<br>(0.95×) | 2.25 MiB<br>(1.05×) | 2.93 MiB<br>(1.36×) |\n'
                      '| `sort` | 126 MiB<br>(1×) | **115 MiB**<br>(0.91×) | 116 MiB<br>(0.92×) | 254 MiB<br>(2.02×) |\n'
                      '| Geometric mean | 1× | **0.93×** | 0.98× | 1.66× |', text)
        # Between rounds: two decimals, ranges rounded outwards (0.893–0.909 → 0.89–0.91), the verdict Kova's.
        self.assertIn('| `nbody` | 0.89–0.91×<br>Kova slower | 0.98–1.02×<br>too close to call | 1.78–1.82×<br>Kova faster |',
                      text)
        # Every figure counts the rows Kova wins and loses.
        self.assertIn("- C: 0.95× Kova's wall time, the geometric mean of 2 workloads (rounds 0.94–0.96×); Kova is faster "
                      "on 0 of 2, slower on 1 and too close to call on 1.", text)
        # Rounds straddling 1.0× make the figure too close to call, not a bare ratio.
        self.assertIn("- Rust: 1.00× Kova's wall time, the geometric mean of 2 workloads (rounds 0.98–1.02×), too close "
                      "to call; Kova is faster on 0 of 2, slower on 0 and too close to call on 2.", text)
        self.assertIn("- Go: 1.27× Kova's wall time, the geometric mean of 2 workloads (rounds 1.26–1.29×); Kova is "
                      "faster on 1 of 2, slower on 1 and too close to call on 0.", text)
        # One C command builds every row.
        self.assertIn('- C: `clang --no-default-config -march=x86-64 -std=gnu11 -O2 -ffp-contract=off -lm`\n', text)
        self.assertIn('- Rust: `cargo build --release` with `RUSTFLAGS=-Ctarget-cpu=x86-64` (`nbody-main`)', text)
        self.assertIn('- Kova: `kova build --release`\n', text)
        self.assertIn('runtime safety checks on', text)
        self.assertIn('**Compiler:** `4ce910cc4` (ReleaseFast)', text)
        self.assertIn('**Host:** Example CPU (Linux 7.2.13), shared host.', text)
        self.assertIn('Example CPU; Linux 7.2.13; timing CPU 5, governor powersave; shared host, bench mode', text)
        self.assertIn('test jobs held', text)
        self.assertIn('- Load at the start of timing: load average: 1.00, 1.00, 1.00; at the end: load average: 2.00, '
                      '1.50, 1.00; highest 1-minute load during timing 2.00.', text)
        # The ratios lead, before any absolute time.
        self.assertLess(text.index('## Ratios'), text.index('## CPU time'))
        self.assertIn("## Ratios\n\nThe figures to compare between machines are these", text)
        self.assertIn('at the start of timing, after bench mode compacted memory: 100; at the end: 90.', text)
        self.assertIn('- Target CPU: every lane builds for the baseline x86-64 instruction set', text)
        self.assertIn('integer overflow wraps, because Cargo\'s release profile turns overflow checks off', text)
        # Few free 2 MiB blocks after bench mode compacted: short of memory, not a command to run.
        self.assertIn('**Warning:** host memory is fragmented: 100 free 2 MiB blocks (order 9 and up in '
                      '/proc/buddyinfo) at the start of timing', text)
        self.assertIn('Bench mode had already compacted memory', text)
        self.assertNotIn(headline.FIX, text)
        # A system share 15 points over the full run's highest round is flagged; one point over is not.
        self.assertIn('| `sort-main` | Kova | 800.0 | 200.0 | **20.0%** | 4.0%–5.0% |', text)
        self.assertIn('| `nbody-main` | Kova | 888.0 | 222.0 | 20.0% | 15.0%–19.0% |', text)
        self.assertIn("**Warning:** System time above the full run's highest round on `sort-main` Kova.", text)

    def test_wall_time_leads_even_when_cpu_time_differs(self):
        data = receipt()
        for result in data['results'].values():
            for sample in result['samples']:
                if sample['lane'] == 'go':
                    sample['wall_ns'] *= 2
        self.assertIn('2.55x', headline.readme_summary(data))
        wall, cpu = headline.render(data).split('## CPU time')
        self.assertIn('2.55×', wall)
        self.assertIn('1.27×', cpu)

    def test_same_work_counts_only_complete_pairs_in_a_partial_run(self):
        data = receipt()
        for key, row in data['prepare']['rows'].items():
            row['ports'] = headline.inputs.PORTS[key]
        del data['results']['nbody-main']
        result = data['results']['sort-main']
        result['errors']['go'] = 'failed'
        for sample in result['samples']:
            if sample['lane'] == 'rust':
                sample['lane'] = 'cpp'
            if sample['lane'] == 'c-handwritten':
                sample['wall_ns'] *= 2
        # Rust is missing, Go failed and C++ reserves its records up front.
        self.assertEqual(headline.inputs.port_summary(data), [
            'Same work relative to Kova (wall time, rows, counts in parentheses): C 2.00× (1); C++ — (0).'])

    def test_six_lanes_render_from_the_receipts_own_list(self):
        # A receipt without `lanes` is one of the first four-lane runs (the published one renders unchanged); a newer
        # one lists its lanes, and every table, figure and paragraph follows them.
        data = receipt()
        data['config']['lanes'] = ['native', 'c-handwritten', 'cpp', 'rust', 'zig-port', 'go']
        data['prepare']['tools'].update({'libstdc++': 'libstdc++ 15 (20260722)', 'zig_llvm': '22.1.8'})
        for key, factor in (('nbody-main', 1), ('sort-main', 100)):
            result = data['results'][key]
            for lane, cpu in (('cpp', 1000), ('zig-port', 1200)):
                result['samples'] += [dict(lane=lane, series=0, round=i, cpu_us=cpu * 1000, wall_ns=cpu * 1_000_000,
                                           sys_us=0, user_us=cpu * 1000,
                                           max_rss_kib=2000 * factor) for i in range(3)]
        for package in data['prepare']['packages'].values():
            package['lanes'].update({
                'cpp': dict(build=['clang++', '-o', '<run>/program', '<checkout>/main.cpp', '--no-default-config',
                                   '-march=x86-64', '-std=c++20', '-O2', '-ffp-contract=off']),
                'zig-port': dict(build=['zig', 'build', '-Doptimize=ReleaseSafe', '-Dcpu=baseline', '--prefix', '<run>'])})
        text = headline.render(data)
        self.assertIn('| Workload | Kova | C | C++ | Rust | Zig | Go |\n| --- | --- | --- | --- | --- | --- | --- |\n'
                      '| `nbody` | 1,110 ms<br>(1×) | **1,000 ms**<br>(0.90×) | **1,000 ms**<br>(0.90×) | 1,110 ms<br>(1.00×) '
                      '| 1,200 ms<br>(1.08×) | 2,000 ms<br>(1.80×) |', text)
        self.assertEqual(headline.readme_summary(data),
                         '| | Kova | C | C++ | Rust | Zig | Go |\n'
                         '| --- | --- | --- | --- | --- | --- | --- |\n'
                         '| Wall time | 1x | **0.95x** | **0.95x** | 1.00x | 1.14x | 1.27x |\n'
                         '| Peak memory | 1x | **0.93x** | 1.19x | 0.98x | 1.19x | 1.66x |')
        self.assertIn("- C++: 0.95× Kova's wall time, the geometric mean of 2 workloads", text)
        self.assertIn("- Zig: 1.14× Kova's wall time, the geometric mean of 2 workloads (rounds 1.12–1.15×); Kova is "
                      "faster on 2 of 2, slower on 0 and too close to call on 0.", text)
        self.assertIn('| Workload | C / Kova | C++ / Kova | Rust / Kova | Zig / Kova | Go / Kova |', text)
        self.assertIn('in Kova and in hand-written C, C++, Rust, Zig and Go, on all 2', text)
        self.assertIn('all six measured on the same CPU', text)
        self.assertIn('a round runs the six programs once', text)
        self.assertIn('- C++: `clang++ --no-default-config -march=x86-64 -std=c++20 -O2 -ffp-contract=off`\n', text)
        self.assertIn('- Zig: `zig build -Doptimize=ReleaseSafe -Dcpu=baseline`\n', text)
        self.assertIn('Go checks bounds, nil pointers and division by zero; integer overflow wraps. C checks nothing. C++ '
                      'checks nothing either: libstdc++\'s assertions (`_GLIBCXX_ASSERTIONS`) are off', text)
        self.assertIn('(the ports set no profile and use no `unsafe`). Zig, built ReleaseSafe, checks integer overflow',
                      text)
        self.assertIn('Kova by its release default; C, C++, Rust and Go by their toolchains\' defaults (Clang '
                      '`-march=x86-64`, Rust `-Ctarget-cpu=x86-64`, Go `GOAMD64=v1`), which some of the commands above '
                      'also state; Zig, which targets the building machine\'s CPU by default, by `-Dcpu=baseline`.',
                      text)
        self.assertIn('- Toolchains: clang 21, libstdc++ 15 (20260722), rustc 1.98, go 1.26, zig 0.17.1 (LLVM 22.1.8), '
                      'glibc 2.42.', text)
        self.assertIn('| `sort-main` | C++ | 1,000.0 | 0.0 | 0.0% | — |', text)
        # The memory table's small row says which programs carry a dynamic loader and C library.
        for sample in data['results']['sort-main']['samples']:
            sample['max_rss_kib'] = 2000
        text = headline.render(data)
        self.assertIn('Kova, Zig and Go programs are linked statically; C, C++ and Rust programs load the C library '
                      '(and C++ its standard library) at startup', text)
        data['config']['smoke'] = True
        self.assertIn('| `sort-main` | pass | pass | pass | pass | pass | pass |', headline.render(data))

    def test_blood_build_and_receipt(self):
        data = receipt()
        data['config'].update(lanes=[*headline.FIRST_LANES, 'blood'], smoke=True)
        data['prepare']['tools']['blood'] = 'blood 0.0.26'
        with TemporaryDirectory() as tmp, mock.patch.object(board.inputs, 'logged') as run, \
                mock.patch.object(board.inputs, 'binary', side_effect=lambda exe, **kw: kw):
            for name, package in data['prepare']['packages'].items():
                dest = Path(tmp) / name
                dest.mkdir()
                package['lanes']['blood'] = board.inputs.port(dest, BENCH / name / 'blood', 'blood')
                self.assertEqual(run.call_args.args[0][:4], ['blood', 'build', '--release', '-o'])
                self.assertEqual(run.call_args.kwargs['env']['BLOOD_CPU'], 'generic')
                self.assertEqual(run.call_args.kwargs['env']['BLOOD_CC'], 'clang')
        text = headline.render(data)
        self.assertIn('- Blood: `BLOOD_CPU=generic BLOOD_CC=clang blood build --release`', text)
        self.assertIn('Blood checks bounds', text)
        self.assertIn('blood 0.0.26', text)

    def test_every_lane_leads_about_equally_often(self):
        # Three rounds of seven lanes: rotating within a row alone, the last four would never run first. Each row
        # continues the rotation where the previous one ended.
        lanes = list(headline.LANES)
        prep = dict(rows={key: dict(package='p', kind='quiet', argv=[]) for key in headline.ROWS},
                    packages=dict(p=dict(lanes={lane: dict(exe=lane, sha256='x') for lane in lanes}, errors={},
                                        excluded={})),
                    launcher=dict(exe='launch', sha256='x'))
        conf = dict(smoke=False, full=False, headline=True, pair=None, reps=3, machine='plain')
        order = []

        def sample(out, action, lane, binary, launcher, tag, timed, *rest):
            if timed:
                order.append(lane)
            return dict(lane=lane, cpu_us=1)

        with TemporaryDirectory() as d, mock.patch.object(board, 'digest', return_value='x'), \
                mock.patch.object(board, 'sample', sample), mock.patch.object(board, 'uptime', return_value=''), \
                mock.patch.object(board, 'memory', return_value=None), redirect_stdout(io.StringIO()):
            for key in headline.ROWS:
                board.measure(Path(d), key, conf, prep, 0)
        first = [order[i] for i in range(0, len(order), len(lanes))]
        self.assertEqual(len(first), 27)
        self.assertEqual(sorted(first.count(lane) for lane in lanes), [3, 4, 4, 4, 4, 4, 4])

    def test_system_shares_from_another_cpu_are_not_compared(self):
        data = receipt()
        data['prepare']['system_reference']['host'] = 'Other CPU'
        text = headline.render(data)
        self.assertIn('ran on another CPU (Other CPU), so its system shares are not compared.', text)
        self.assertIn('| `sort-main` | Kova | 800.0 | 200.0 | 20.0% | — |', text)
        self.assertNotIn('System time above', text)
        data['prepare'].pop('system_reference')
        self.assertIn('No full run was available to compare system shares with.', headline.render(data))
        self.assertNotIn('<run>', text)
        self.assertNotIn('<checkout>', text)

    def test_missing_lane_leaves_the_row_out_of_its_figure(self):
        data = receipt()
        data['results']['sort-main']['errors']['go'] = 'exit 1'
        text = headline.render(data)
        self.assertIn('Kova is faster on 1 of 1, slower on 0', text)
        self.assertIn('Not in the Go figure (a lane failed or was not comparable): `sort-main`.', text)
        # Without Go, three lanes tie for the lowest: each is bold.
        self.assertIn('| `sort` | **1,000 ms**<br>(1×) | **1,000 ms**<br>(1.00×) | **1,000 ms**<br>(1.00×) | — |', text)
        self.assertIn('| Geometric mean | 1× | **0.95×** | 1.00× | 1.80× |', text)

    def test_small_workloads_share_a_memory_row(self):
        data = receipt()
        for sample in data['results']['sort-main']['samples']:
            sample['max_rss_kib'] //= 100
        text = headline.render(data)
        self.assertIn('those workloads share one row', text)
        self.assertIn('| `nbody`, `sort` | 1.26–2.15 MiB<br>(1×) | 1.15–2.05 MiB<br>(0.91–0.96×) | '
                      '1.16–2.25 MiB<br>(0.92–1.05×) | 2.54–2.93 MiB<br>(1.36–2.02×) |\n'
                      '| Geometric mean | 1× | **0.93×** | 0.98× | 1.66× |', text)

    def test_smoke_lists_output_checks_without_figures(self):
        data = receipt()
        data['config']['smoke'] = True
        for key in data['results']:
            data['results'][key]['samples'] = []
        data['results']['sort-main']['checks'].pop('rust')
        data['results']['sort-main']['errors']['rust'] = 'exit 1'
        text = headline.render(data)
        self.assertIn('**Untimed check (`--smoke`): no figures.**', text)
        self.assertIn('output checked once in this session, without timing.', text)
        self.assertIn('| `sort-main` | pass | pass | failed | pass |', text)
        self.assertNotIn('geometric mean of', text)
        self.assertNotIn('## CPU time', text)
        self.assertNotIn('## Between rounds', text)

    def test_only_a_headline_receipt_renders(self):
        data = receipt()
        data['config'].pop('headline')
        with self.assertRaisesRegex(ValueError, 'not a --headline receipt'):
            headline.render(data)

    def test_render_headline_reads_a_receipt_without_measuring(self):
        with TemporaryDirectory() as d:
            path = Path(d) / 'headline.json.gz'
            with gzip.open(path, 'wt') as f:
                json.dump(receipt(), f)
            out = io.StringIO()
            with mock.patch.object(sys, 'argv', ['bench.py', '--render-headline', str(path)]), \
                    mock.patch.object(board.sp, 'run') as run, redirect_stdout(out):
                self.assertEqual(board.main(), 0)
            run.assert_not_called()
            self.assertEqual(out.getvalue(), headline.render(receipt()))
            for extra in (['--full'], ['--render-results']):
                with self.subTest(extra=extra), mock.patch.object(sys, 'argv', ['bench.py', '--render-headline',
                                                                               str(path), *extra]), \
                        redirect_stderr(io.StringIO()), self.assertRaises(SystemExit):
                    board.main()

    def test_published_headline_matches_its_receipt(self):
        path = BENCH / 'results/headline.json.gz'
        if not path.exists():
            self.skipTest('no published headline receipt')
        page = (BENCH / 'results/HEADLINE.md').read_text()
        data = read_receipt(path)
        self.assertEqual(headline.render(data), page)
        # The project README quotes the summary table.
        readme = (BENCH.parent / 'README.md').read_text()
        self.assertIn(headline.readme_summary(data), readme)

    def test_containerfile_pins_the_published_toolchains(self):
        """bench/Containerfile gives a reader the published receipt's Zig, Go, Rust, Clang and libstdc++, and the
        project's Zig."""
        path = BENCH / 'results/headline.json.gz'
        if not path.exists():
            self.skipTest('no published headline receipt')
        tools = read_receipt(path)['prepare']['tools']
        text = (BENCH / 'Containerfile').read_text()
        pins = dict(line.removeprefix('ARG ').split('=', 1) for line in text.splitlines() if line.startswith('ARG '))
        self.assertEqual(tools['go'].split()[2].split('-')[0], f'go{pins["GO"]}')
        self.assertEqual(tools['rustc'].split()[1], pins['RUST'])
        self.assertEqual(tools['cargo'].split()[1], pins['RUST'])
        self.assertEqual(tools['clang'].split()[2], pins['LLVM'])
        self.assertEqual(tools['zig'], pins['ZIG'])
        if 'blood' in tools:
            self.assertEqual(tools['blood'].split()[1], pins['BLOOD'])
        # A receipt with a C++ lane names its libstdc++ by release and snapshot date; the image checks that its
        # package defines that date.
        if 'clang++' in tools:
            self.assertEqual(tools['clang++'].split()[2], pins['LLVM'])
        if 'libstdc++' in tools:
            self.assertEqual(tools['libstdc++'],
                             f'libstdc++ {pins["LIBSTDCXX"].split(".")[0]} ({pins["LIBSTDCXX_SNAPSHOT"]})')
        self.assertIn('grep -qx "#define __GLIBCXX__ $LIBSTDCXX_SNAPSHOT"', text)
        sys.path.insert(0, str(board.ROOT / 'tools/gate'))
        import workflow
        self.assertEqual((pins['ZIG'], pins['ZIG_SHA256']), (workflow.ZIG, workflow.PLATFORMS['linux-x86_64'][1]))
        # The distribution, and so the C library, of the receipt's host.
        self.assertIn('FROM registry.fedoraproject.org/fedora:43\n', text)
        self.assertIn('.fc43.', tools['kernel'])

    def test_system_reference_from_a_full_receipt(self):
        data = receipt()
        data['config']['reps'] = 3
        reference = headline.system_reference(data)
        self.assertEqual(reference['shares']['sort-main']['native'], [198 / 990, 202 / 1010])
        self.assertEqual(reference['shares']['sort-main']['go'], [0, 0])
        self.assertEqual((reference['git'], reference['host']), ('abc123', 'Example CPU'))

    def test_memory_warning_threshold(self):
        self.assertIsNone(headline.memory_warning(dict(memory=snapshot(headline.LOW_FREE_2M))))
        self.assertIsNone(headline.memory_warning(dict(memory=None)))
        self.assertIn('As root, before timing: sync;', headline.memory_warning(dict(memory=snapshot(0))))
        self.assertNotIn('As root', headline.memory_warning(dict(memory=snapshot(0), isolated=True)))

    def test_ranges_round_outwards(self):
        self.assertEqual(headline.span(.993, 1.005), '0.99–1.01×')
        self.assertEqual(headline.span(1.04, 1.07), '1.04–1.07×')  # exact values stay put
        self.assertEqual(headline.span(.996, .999), '0.99–1.00×')

    def test_figure_lies_within_its_range_on_a_noisy_run(self):
        def data(rows):
            """A receipt of C / Kova round ratios per row, Kova at 100 ms every round."""
            samples = lambda ratios: [dict(lane=lane, series=0, round=i, wall_ns=cpu) for i, r in enumerate(ratios)
                                      for lane, cpu in (('native', 100_000), ('c-handwritten', round(r * 100_000)))]
            return dict(config=dict(reps=len(rows[0])), prepare=dict(rows={f'r{i}': {} for i in range(len(rows))}),
                        results={f'r{i}': dict(samples=samples(r), errors={}, spread=[{}]) for i, r in enumerate(rows)})

        # Three rows fast in two rounds each, each in another round; every round's own mean is 0.88^(2/5) = 0.950×,
        # while the figure is 0.88^(3/5) = 0.926×. The range is the same mean of the rows' lowest and highest rounds.
        noisy = [(1, .88, .88), (.88, 1, .88), (.88, .88, 1), (1, 1, 1), (1, 1, 1)]
        c = headline.comparison(data(noisy), 'c-handwritten')
        self.assertEqual((round(c['mean'], 6), *(round(v, 6) for v in c['spread'])),
                         (round(.88 ** .6, 6), round(.88 ** .6, 6), 1))
        self.assertEqual(headline.figure(c, 'C'), "C: 0.93× Kova's wall time, the geometric mean of 5 workloads "
                                                  "(rounds 0.92–1.00×), too close to call; Kova is faster on 0 of 5, "
                                                  "slower on 0 and too close to call on 5.")
        rng = random.Random(1)
        for _ in range(500):
            reps, n = rng.randint(3, 5), rng.randint(1, 9)
            receipt_ = data([[rng.uniform(.7, 1.3) for _ in range(reps)] for _ in range(n)])
            receipt_['results'] = {k: dict(r, samples=[dict(s, wall_ns=round(s['wall_ns'] * rng.uniform(.8, 1.2)))
                                                       for s in r['samples']]) for k, r in receipt_['results'].items()}
            c = headline.comparison(receipt_, 'c-handwritten')
            self.assertLessEqual(c['spread'][0], c['mean'] + 1e-12)
            self.assertLessEqual(c['mean'], c['spread'][1] + 1e-12)


class HeadlineRunTest(unittest.TestCase):
    def run_main(self, out, *opts, env=None):
        argv = ['bench.py', str(out), '--kova', sys.executable, *opts]
        with mock.patch.object(sys, 'argv', argv), redirect_stdout(io.StringIO()), \
                redirect_stderr(io.StringIO()) as stderr, \
                mock.patch.dict(board.os.environ, {'KOVA_REMOTE_HOST': '', **(env or {})}), \
                mock.patch.object(board.sp, 'run', return_value=mock.Mock(returncode=0)) as run, \
                mock.patch.object(board, 'wait_for', return_value=0) as timing, \
                mock.patch.object(common, 'PROC', Path('/nonexistent')), \
                mock.patch.object(headline, 'uptime', return_value='up 1 day, load average: 1.00, 1.00, 1.00'):
            board.main()
        return board.read(out / 'config.json'), run, timing, stderr.getvalue()

    def test_headline_times_nine_rows_seven_lanes_in_one_quiet_session(self):
        with TemporaryDirectory() as d:
            out = Path(d) / 'run'
            conf, run, timing, _ = self.run_main(out, '--headline', '--hold-tests')
            self.assertEqual(conf['only'], list(headline.ROWS))
            self.assertEqual((conf['compile_only'], conf['runtime_only'], conf['cached'], conf['reps'], conf['quiet'],
                              conf['full'], board.mode(conf)), ([], True, False, 3, True, False, 'headline'))
            # The receipt names its lanes, so that the page renders from them.
            self.assertEqual(conf['lanes'], ['native', 'c-handwritten', 'cpp', 'rust', 'zig-port', 'go', 'blood'])
            run.assert_called_once_with([board.HEAVY, 'test', '--', *board.SCRIPT, '_prepare', out])
            timing.assert_called_once_with(
                [board.HEAVY, 'measure-quiet', '--hold-tests', '--', *board.SCRIPT, '_timing', out], None)
        self.assertEqual(board.runtime_references('sort', ['sort-main'], conf, {}, 'm', None),
                         (['c-handwritten', 'cpp', 'rust', 'zig-port', 'go', 'blood'],
                          dict(keys={}, cached={}, live={}, drift={})))
        with TemporaryDirectory() as d:
            out = Path(d) / 'run'
            conf, run, timing, _ = self.run_main(out, '--headline', '--smoke')
            self.assertEqual((conf['quiet'], board.mode(conf)), (False, 'smoke'))
            self.assertEqual([c.args[0][1] for c in run.call_args_list], ['test', 'test'])
            timing.assert_not_called()

    def test_headline_takes_a_fixed_set(self):
        for opts in (['--only', 'sort'], ['--full'], ['--quiet'], ['--runtime-only'], ['--burst'],
                     ['--pair', sys.executable]):
            with self.subTest(opts=opts), TemporaryDirectory() as d, self.assertRaises(SystemExit):
                self.run_main(Path(d) / 'run', '--headline', *opts)

    def test_preflight_warns_on_fragmented_memory(self):
        with TemporaryDirectory() as d:
            proc = Path(d) / 'proc'
            proc.mkdir()
            (proc / 'buddyinfo').write_text('Node 0, zone   Normal 9 9 9 9 9 9 9 9 9 3 1\n')
            (proc / 'vmstat').write_text('compact_stall 0\n')
            with mock.patch.object(common, 'PROC', proc), redirect_stderr(io.StringIO()) as stderr:
                board.preflight(headline.host_state())
            self.assertIn('WARNING: host memory is fragmented: 5 free 2 MiB blocks', stderr.getvalue())
            self.assertIn(headline.FIX, stderr.getvalue())

    def test_other_modes_plan_the_same_rows_and_lanes(self):
        """--headline leaves the default, --full and --pair configurations as they were."""
        common_conf = dict(pair=None, compile_only=['10k', '30k', '100k', 'llm_server', 'http_tls'], smoke=False,
                           build_only=False, runtime_only=False, burst=False, bench_mode='auto', machine='shared',
                           timing_cpu=5)
        expected = {
            (): dict(common_conf, only=board.inputs.select(None, False), full=False, quiet=False, cached=True, reps=3,
                     build_reps=1),
            # --full: the long rows at their own rounds, builds at one; --reps sets every row's and build's.
            ('--full',): dict(common_conf, only=board.inputs.select(None, True), full=True, quiet=True, cached=False,
                              reps=3, build_reps=1, long_rows=True),
            ('--full', '--reps', '5'): dict(common_conf, only=board.inputs.select(None, True), full=True, quiet=True,
                                            cached=False, reps=5, build_reps=5, long_rows=False),
            ('--pair', sys.executable): dict(common_conf, pair=sys.executable, only=board.inputs.select(None, False),
                                             full=False, quiet=False, cached=False, reps=5, build_reps=5),
        }
        self.assertIn('frontend', expected[('--full',)]['only'])
        self.assertIn('frontend', expected[()]['only'])
        for opts, want in expected.items():
            with self.subTest(opts=opts), TemporaryDirectory() as d, \
                    mock.patch.object(board, 'run_timing', return_value=0):
                conf = self.run_main(Path(d) / 'run', *opts, env={'KOVA_BENCH_MODE': 'auto'})[0]
                for key in ('kova', 'argv'):
                    conf.pop(key)
                self.assertEqual(conf, deepcopy(want))



class PlainMachineTest(unittest.TestCase):
    """A machine without the shared-host marker: a reader's Linux, a CI runner, a container."""

    def setUp(self):
        self.enterContext(mock.patch.object(board, 'SHARED_HOST', False))

    def run_main(self, out, *opts):
        argv = ['bench.py', str(out), '--kova', sys.executable, *opts]
        with mock.patch.object(sys, 'argv', argv), redirect_stdout(io.StringIO()), \
                redirect_stderr(io.StringIO()) as stderr, \
                mock.patch.object(board.sp, 'run', return_value=mock.Mock(returncode=0)) as run, \
                mock.patch.object(board, 'wait_for') as session, \
                mock.patch.object(board.os, 'sched_setaffinity') as pin, \
                mock.patch.object(board, 'timing_cpu', return_value=3), \
                mock.patch.object(board, 'run_timing', return_value=0) as timing:
            try:
                code = board.main()
            except SystemExit as e:
                code = e.code
        return code, run, session, pin, timing, stderr.getvalue()

    def test_headline_runs_its_steps_directly_and_times_on_one_cpu(self):
        with TemporaryDirectory() as d:
            out = Path(d) / 'run'
            code, run, session, pin, timing, _ = self.run_main(out, '--headline')
            self.assertEqual(code, 0)
            conf = board.read(out / 'config.json')
            self.assertEqual((conf['machine'], conf['timing_cpu'], conf['quiet'], board.mode(conf)),
                             ('plain', 3, True, 'headline'))
            self.assertFalse(board.counted(conf))
            run.assert_called_once_with([*board.SCRIPT, '_prepare', out])
            session.assert_not_called()
            self.assertEqual(pin.call_args_list, [mock.call(0, {3}), mock.call(0, board.os.sched_getaffinity(0))])
            timing.assert_called_once_with(out, conf, None)

    def test_smoke_runs_anywhere_without_the_queue(self):
        for opts in (['--smoke'], ['--headline', '--smoke'], ['--smoke', '--only', 'sort'], ['--smoke', '--full']):
            with self.subTest(opts=opts), TemporaryDirectory() as d:
                out = Path(d) / 'run'
                code, run, session, pin, _, _ = self.run_main(out, *opts)
                self.assertEqual(code, 0)
                self.assertEqual([c.args[0] for c in run.call_args_list],
                                 [[*board.SCRIPT, '_prepare', out], [*board.SCRIPT, '_timing', out]])
                session.assert_not_called()
                pin.assert_not_called()

    def test_shared_host_modes_are_refused_by_name(self):
        for opts in ([], ['--quiet'], ['--full'], ['--pair', sys.executable], ['--headline', '--hold-tests']):
            with self.subTest(opts=opts), TemporaryDirectory() as d:
                code, run, *_, stderr = self.run_main(Path(d) / 'run', *opts)
                self.assertEqual(code, 2)
                run.assert_not_called()
                self.assertIn('shared host', stderr)
                if '--hold-tests' not in opts:
                    self.assertIn('A plain machine runs --smoke and --headline', stderr)

    def test_other_platforms_are_refused(self):
        with TemporaryDirectory() as d, mock.patch.object(board.platform, 'machine', return_value='aarch64'):
            code, run, *_, stderr = self.run_main(Path(d) / 'run', '--headline', '--smoke')
        self.assertEqual(code, 2)
        run.assert_not_called()
        self.assertIn('x86-64 Linux programs', stderr)

    def test_missing_toolchains_are_named_before_anything_runs(self):
        found = lambda tool: None if tool in ('go', 'cargo', 'rustc') else f'/usr/bin/{tool}'
        for opts in (['--headline'], ['--headline', '--smoke']):
            with self.subTest(opts=opts), TemporaryDirectory() as d, mock.patch.object(board.shutil, 'which', found):
                code, run, *_, stderr = self.run_main(Path(d) / 'run', *opts)
                self.assertEqual(code, 2)
                run.assert_not_called()
                self.assertIn('these are not on PATH: cargo (Rust with Cargo), rustc (Rust with Cargo), go (Go). '
                              'Install them, or run in the image of bench/Containerfile', stderr)

    def test_timing_cpu_is_the_fastest_highest_numbered(self):
        with TemporaryDirectory() as d, mock.patch.object(board, 'CPU_SYSFS', Path(d)), \
                mock.patch.object(board.os, 'sched_getaffinity', return_value={0, 1, 2, 3, 4}):
            self.assertEqual(board.timing_cpu(), 4)  # no cpufreq: the highest-numbered
            for cpu, khz in [(0, 5000000), (1, 5000000), (2, 3800000), (3, 3800000)]:
                (Path(d) / f'cpu{cpu}/cpufreq').mkdir(parents=True)
                (Path(d) / f'cpu{cpu}/cpufreq/cpuinfo_max_freq').write_text(f'{khz}\n')
            self.assertEqual(board.timing_cpu(), 1)  # a performance core of a hybrid CPU
            # A container's cpuset: only the CPUs it may use count, down to one.
            for allowed, cpu in [({0, 2, 3}, 0), ({2, 3}, 3), ({9}, 9)]:
                with mock.patch.object(board.os, 'sched_getaffinity', return_value=allowed):
                    self.assertEqual(board.timing_cpu(), cpu)

    def plain(self, load_1m, cpus=4):
        data = receipt()
        data['config'].update(machine='plain', hold_tests=False)
        data['host'].update(isolated=False, cpus=cpus, affinity=[3])
        data['prepare']['tools'].update(measurement_cpu=3, cpu_policy=dict(
            scaling_governor='schedutil', scaling_min_freq='400000', scaling_max_freq='4200000'))
        for r in data['results'].values():
            r['series'][0]['load_end'] = f'12:00 up 1 day, load average: {load_1m:.2f}, 1.50, 1.00'
        return data

    def test_receipt_and_page_are_marked(self):
        text = headline.render(self.plain(1.5))
        self.assertIn('**Host:** Example CPU (Linux 7.2.13), plain machine.', text)
        self.assertIn('timing CPU 3, governor schedutil, 0.40–4.20 GHz; plain machine: pinned to that CPU, other work '
                      'not kept off it.', text)
        self.assertIn('highest 1-minute load during timing 1.50 on 4 CPUs.', text)
        self.assertNotIn('the machine was busy', text)
        self.assertNotIn('bench mode', text.split('## How it was built and run')[1].split('## Between rounds')[0])

    def test_busy_machine_warns(self):
        # Other work on more than half the CPUs, beside the run itself.
        self.assertIsNone(headline.busy_warning(self.plain(3.0)))
        warning = headline.busy_warning(self.plain(3.01))
        self.assertIn('the machine was busy: the 1-minute load average reached 3.01 during timing, on 4 CPUs', warning)
        self.assertIn(f'**Warning:** {warning}', headline.render(self.plain(3.01)))
        smoke = self.plain(9)
        smoke['config']['smoke'] = True
        self.assertIsNone(headline.busy_warning(smoke))
        shared = receipt()
        shared['host']['cpus'] = 1
        self.assertIsNone(headline.busy_warning(shared))


if __name__ == '__main__':
    unittest.main()
