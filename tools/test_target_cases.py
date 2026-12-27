import functools
import io
import json
from pathlib import Path
import platform
import sys
import tempfile
import unittest
from unittest.mock import patch

import target_cases as tc

sys.path.append(str(tc.REUSE.parent))
import orders  # noqa: E402
import reuse  # noqa: E402


def rows(**statuses):
    return {name: {'case': name, 'status': status, **({'first_blocker': 'error[not-supported]: x'} if status == 'decline' else {})}
            for name, status in statuses.items()}


def setUpModule():
    """No command reuses a store, whatever reuse.USED_BY names: the plans expected here don't change with it."""
    unittest.addModuleCleanup(setattr, reuse, 'USED_BY', reuse.USED_BY)
    reuse.USED_BY = ()


class Ratchet(unittest.TestCase):
    def test_parses_passes_and_known_failures_and_writes_them_back(self):
        text = '# header\nb\na\n\n# known\nfail c: no traces yet\n'
        ratchet = tc.parse_ratchet(text)
        self.assertEqual(ratchet.passing, {'a', 'b'})
        self.assertEqual(ratchet.failing, {'c': 'no traces yet'})
        self.assertEqual(tc.parse_ratchet(tc.format_ratchet('linux-arm64', ratchet)), ratchet)
        with self.assertRaises(ValueError):
            tc.parse_ratchet('fail c\n')  # a known failure says why
        with self.assertRaises(ValueError):
            tc.parse_ratchet('c\nfail c: why\n')
        with self.assertRaises(ValueError):
            tc.parse_ratchet('qemu c: why\nfail c: why\n')

    def test_a_page_has_a_ratchet_and_no_lane_on_a_machine(self):
        self.assertIn('browser-wasm', tc.RATCHETS)
        self.assertNotIn('browser-wasm', {**tc.NATIVE, **tc.REMOTE_LANES})
        *_, script = tc.TARGETS['browser-wasm'].split()
        self.assertTrue(Path(script).is_file())

    def test_a_qemu_line_is_a_pass_natively_and_a_known_failure_under_qemu(self):
        ratchet = tc.parse_ratchet('a\nqemu b: no library for qemu-user\nfail c: why\n')
        self.assertEqual(ratchet.qemu, {'b': 'no library for qemu-user'})
        self.assertEqual(tc.parse_ratchet(tc.format_ratchet('linux-arm64', ratchet)), ratchet)
        self.assertEqual(ratchet.on(qemu=False), tc.Ratchet({'a', 'b'}, {'c': 'why'}))
        self.assertEqual(ratchet.on(qemu=True), tc.Ratchet({'a'}, {'b': 'no library for qemu-user', 'c': 'why'}))

    def test_judge_fails_regressions_and_unknown_failures_and_finds_new_passes(self):
        ratchet = tc.Ratchet({'kept', 'lost', 'gone'}, {'known': 'why'})
        report = rows(kept='pass', lost='decline', known='fail', wrong='fail', fresh='pass', later='decline')
        problems, new, stale = tc.judge('linux-arm64', report, ratchet, existing=set(report))
        self.assertEqual(problems, ['FAIL lost: passed on linux-arm64 before, now decline: error[not-supported]: x',
                                    'FAIL wrong: wrong result on linux-arm64'])
        self.assertEqual((new, stale), (['fresh'], ['gone']))

    def test_judge_fails_a_passing_case_the_report_lacks_where_the_lane_ran_it(self):
        ratchet = tc.Ratchet({'kept', 'unrun'})
        report = rows(kept='pass')
        self.assertEqual(tc.judge('linux-arm64', report, ratchet, existing={'kept', 'unrun'})[0],
                         ["FAIL unrun: passed on linux-arm64 before, now missing from the lane's report"])
        self.assertEqual(tc.judge('linux-arm64', report, ratchet, existing={'kept', 'unrun'}, scope=['kept'])[0], [])


class Sample(unittest.TestCase):
    def cases(self, root, specs):
        paths = {}
        for subject, name, source, *rest in specs:
            path = paths[name] = root / subject / name
            path.mkdir(parents=True)
            (path / 'expected.txt').write_text('')
            (path / 'main.kova').write_text(source)
            for file, text in (rest[0] if rest else {}).items():
                (path / file).write_text(text)
        return paths

    def test_picks_per_subject_the_cheap_cases_with_features_the_others_lack(self):
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp:
            many = 'fn main() { let m = Map.new(); spawn work(m) }\n'
            paths = self.cases(Path(tmp), [
                ('a', 'few', 'fn main() { let x = 1 }\n'),
                ('a', 'few_twin', 'fn main() { let x = 1 }\n'),
                ('a', 'many', many),
                ('a', 'many_runs', many, {'runs.txt': 'main\n# note\nmain\n', 'tests.txt': 'check\n'}),
                *(('b', f'b{i}', many) for i in range(4)),
            ])
            # `few_twin` adds nothing to `few`; `many_runs` costs three times `many` for the same words.
            picks = {'many', 'few', 'b0', 'b1'}
            self.assertEqual(tc.sample(paths.keys(), paths, per_subject=2), picks)
            self.assertEqual(tc.sample(sorted(paths, reverse=True), paths, per_subject=2), picks)
            self.assertEqual(tc.case_shape(paths['many_runs'])[1], 3 * tc.case_shape(paths['many'])[1])
            paths.update(self.cases(Path(tmp), [('c', 'dev_x', 'fn main() {}\n', {'x.c': ''})]))
            self.assertEqual(tc.sample(paths.keys(), paths, per_subject=2), picks | {'dev_x'})
            self.assertLessEqual({b'#dev', b'#c', b'fn'}, tc.case_shape(paths['dev_x'])[0])


class Check(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(dir='/var/tmp')
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.addCleanup(patch.stopall)
        patch.object(tc, 'ROOT', self.root).start()
        patch.object(tc, 'corpus', return_value={'a', 'b', 'c'}).start()
        (self.root / 'tests/targets').mkdir(parents=True)
        self.path = self.root / 'tests/targets/linux-arm64.txt'
        self.path.write_text(tc.format_ratchet('linux-arm64', tc.Ratchet({'a', 'old'}, {'c': 'why'})))
        self.report = self.root / 'report.jsonl'

    def check(self, report, **kwargs):
        self.report.write_text(''.join(json.dumps(row) + '\n' for row in report.values()))
        out = io.StringIO()
        return tc.check('linux-arm64', self.report, out=out, **kwargs), out.getvalue()

    def test_new_passes_fail_until_recorded_and_record_drops_removed_cases(self):
        report = rows(a='pass', b='pass', c='pass')
        status, text = self.check(report)
        self.assertEqual(status, 1)
        self.assertIn("FAIL: 2 case(s) pass on linux-arm64 that tests/targets/linux-arm64.txt doesn't name as passing: b, c", text)
        self.assertIn('--only linux-arm64 --filter==b,=c -Dupdate=true', text)
        self.assertEqual(self.check(report, new_ok=True)[0], 1)  # `old` no longer exists
        status, text = self.check(report, qemu=True, record=True)
        self.assertEqual(status, 0, text)
        self.assertEqual(tc.read_ratchet('linux-arm64'), tc.Ratchet({'a', 'b', 'c'}))
        self.assertEqual(self.check(report), (0, 'target cases: linux-arm64: 3 passed (0 beyond the ratchet), '
                                                 '0 not yet, 0 failed (0 known), 0 not run\n'))

    def test_removed_cases_alone_fail_naming_a_command_that_drops_them_from_every_ratchet(self):
        macos = self.root / 'tests/targets/macos-arm64.txt'
        macos.write_text(tc.format_ratchet('macos-arm64', tc.Ratchet({'b', 'old'}, {'gone': 'why'}, {'c': 'why'})))
        status, text = self.check(rows(a='pass', c='fail'), qemu=True)
        self.assertEqual(status, 1)
        # No --filter: one that names only removed cases selects nothing, so `fast` records nothing.
        self.assertIn('names case(s) that no longer exist: old; drop them: python3 tools/target_cases.py drop-removed',
                      text)
        out = io.StringIO()
        with patch('sys.stdout', out):
            self.assertEqual(tc.main(['drop-removed']), 0)
        self.assertEqual(tc.read_ratchet('linux-arm64'), tc.Ratchet({'a'}, {'c': 'why'}))
        self.assertEqual(tc.read_ratchet('macos-arm64'), tc.Ratchet({'b'}, {}, {'c': 'why'}))
        self.assertEqual(self.check(rows(a='pass', c='fail'), qemu=True), (
            0, 'target cases: linux-arm64: 1 passed (0 beyond the ratchet), 0 not yet, 1 failed (1 known), 0 not run\n'))
        self.assertIn('target ratchet: linux-arm64: dropped 1 removed case(s)\n  - old\n'
                      'target ratchet: macos-arm64: dropped 2 removed case(s)\n  - gone\n  - old\n', out.getvalue())
        self.assertNotIn('macos-arm64-written', out.getvalue())
        self.assertFalse((self.root / 'tests/targets/macos-arm64-written.txt').exists())  # nothing to drop: untouched
        out = io.StringIO()
        tc.drop_removed(out)
        self.assertEqual(out.getvalue(), 'target ratchet: no ratchet names a removed case\n')

    def test_a_report_cut_off_mid_row_fails_in_one_line(self):
        whole = ''.join(json.dumps(row) + '\n' for row in rows(a='pass', b='pass').values())
        for cut in (whole[:-10], whole + '{"case": "c"}\n', whole + '[1]\n'):
            self.report.write_text(cut)
            out = io.StringIO()
            self.assertEqual(tc.check('linux-arm64', self.report, record=True, qemu=True, out=out), 1)
            self.assertEqual(out.getvalue().count('\n'), 1, out.getvalue())
            self.assertIn(f'FAIL: linux-arm64: {self.report} is cut off: line ', out.getvalue())
        self.assertEqual(tc.read_ratchet('linux-arm64'), tc.Ratchet({'a', 'old'}, {'c': 'why'}))  # nothing recorded

    def test_a_sample_is_judged_on_its_cases_alone_and_says_so(self):
        self.path.write_text(tc.format_ratchet('linux-arm64', tc.Ratchet({'a', 'b'})))
        # `b` passes but is outside the sample: neither run nor missing.
        self.assertEqual(self.check(rows(a='pass'), scope={'a'}, sampled=True, new_ok=True), (
            0, 'target cases: linux-arm64: 1 passed (0 beyond the ratchet), 0 not yet, 0 failed (0 known), 0 not run; '
               'a sample: 1 of the 2 cases the ratchet names as passing, 3 a subject\n'))
        status, text = self.check(rows(a='decline'), scope={'a'}, sampled=True, new_ok=True)
        self.assertEqual(status, 1)
        self.assertIn('FAIL a: passed on linux-arm64 before, now decline', text)

    def test_record_keeps_a_regression_failing(self):
        status, text = self.check(rows(a='decline', b='not-run', c='fail'), qemu=True, record=True)
        self.assertEqual(status, 1)
        self.assertIn('FAIL a: passed on linux-arm64 before, now decline', text)
        self.assertEqual(tc.read_ratchet('linux-arm64'), tc.Ratchet({'a'}, {'c': 'why'}))


    def test_a_qemu_line_holds_natively_and_is_excused_under_qemu(self):
        self.path.write_text(tc.format_ratchet('linux-arm64', tc.Ratchet({'a'}, {}, {'b': 'qemu remaps signals'})))
        status, text = self.check(rows(a='pass', b='fail'))
        self.assertEqual(status, 1)
        self.assertIn('FAIL b: passed on linux-arm64 before, now fail', text)
        self.assertEqual(self.check(rows(a='pass', b='pass'))[0], 0)
        self.assertEqual(self.check(rows(a='pass', b='fail'), qemu=True)[0], 0)
        self.assertEqual(self.check(rows(a='pass', b='decline'), qemu=True)[0], 0)
        # Under qemu-user a pass of it is new, and moves up when recorded.
        status, text = self.check(rows(a='pass', b='pass'), qemu=True)
        self.assertEqual(status, 1)
        self.assertIn("FAIL: 1 case(s) pass on linux-arm64 that tests/targets/linux-arm64.txt doesn't name as passing: b", text)
        self.assertEqual(self.check(rows(a='pass', b='pass'), qemu=True, record=True)[0], 0)
        self.assertEqual(tc.read_ratchet('linux-arm64'), tc.Ratchet({'a', 'b'}))

    def test_a_case_refused_for_a_tool_this_host_lacks_is_not_run_not_failed(self):
        refused = 'error[not-supported]: a program with C for linux-arm64 builds with Clang, and there is no `clang` on the PATH: install Clang'
        report = {'a': {'case': 'a', 'status': 'decline', 'first_blocker': refused}, 'c': {'case': 'c', 'status': 'fail'}}
        status, text = self.check(report, new_ok=True, missing=['clang'])
        self.assertEqual(status, 1, text)  # `old` no longer exists, nothing else
        self.assertNotIn('FAIL a', text)
        self.assertIn('0 not yet, 1 failed (1 known), 1 not run', text)
        self.assertIn("not run: 1 case(s) build with `clang`, which isn't on the PATH here: a", text)
        # Where the tool is on the PATH, the same refusal is a regression.
        self.assertIn('FAIL a: passed on linux-arm64 before, now decline', self.check(report, missing=['ld.lld'])[1])

    def test_the_cross_c_tools_follow_cc_as_kova_does(self):
        self.assertEqual(tc.cross_c_tools({}), ['clang', 'ld.lld'])
        self.assertEqual(tc.cross_c_tools({'CC': '/opt/llvm/bin/clang-21 -O1'}), ['/opt/llvm/bin/clang-21', 'ld.lld'])
        self.assertEqual(tc.cross_c_tools({'CC': 'ccache gcc'}), ['clang', 'ld.lld'])
        self.assertEqual(tc.missing_cross_c_tools(env={'PATH': self.tmp.name}), ['clang', 'ld.lld'])
        self.assertEqual(tc.missing_cross_c_tools('browser-wasm', {'PATH': self.tmp.name}), ['emcc'])
        header = {'status': 'decline', 'first_blocker': "c.h:1:1: error[c-header]: 'stdio.h' not found"}
        self.assertEqual(tc.unbuilt({'a': header}, ['emcc']), {'a': 'emcc'})
        self.assertEqual(tc.unbuilt({'a': header}, ['clang']), {})


    def test_a_target_with_no_qemu_lane_records_on_its_machine_and_notes_removed_cases(self):
        path = self.root / 'tests/targets/macos-arm64.txt'
        path.write_text(tc.format_ratchet('macos-arm64', tc.Ratchet({'a', 'old'}, {'c': 'why'})))
        self.assertIn('Written by `python3 tools/target_cases.py remote macos-arm64 REPORT --record`', path.read_text())
        self.report.write_text(''.join(json.dumps(row) + '\n' for row in rows(a='pass', b='pass', c='fail').values()))
        out = io.StringIO()
        self.assertEqual(tc.check('macos-arm64', self.report, new_ok=True, out=out), 0)
        self.assertIn('note: tests/targets/macos-arm64.txt names case(s) that no longer exist: old', out.getvalue())
        self.assertIn('record them: python3 tools/target_cases.py remote macos-arm64 REPORT --record', out.getvalue())
        self.assertEqual(tc.check('macos-arm64', self.report, out=io.StringIO()), 1)
        self.assertEqual(tc.check('macos-arm64', self.report, record=True, out=io.StringIO()), 0)
        self.assertEqual(tc.read_ratchet('macos-arm64'), tc.Ratchet({'a', 'b'}, {'c': 'why'}))
        with self.assertRaises(SystemExit), patch('sys.stderr', io.StringIO()):
            tc.main(['check', 'linux-arm64', str(self.report), '--record'])  # it records under qemu-user

    def test_the_macos_written_pass_has_a_ratchet_of_its_own_recorded_from_the_mac(self):
        self.report.write_text(''.join(json.dumps(row) + '\n' for row in rows(a='pass', b='fail').values()))
        out = io.StringIO()
        self.assertEqual(tc.check('macos-arm64-written', self.report, record=True, out=out), 1)  # b failed
        path = self.root / 'tests/targets/macos-arm64-written.txt'
        self.assertEqual(tc.read_ratchet('macos-arm64-written'), tc.Ratchet({'a'}))
        self.assertIn("pass on macos-arm64-written (written executables, linked by kova's own Mach-O linker)",
                      path.read_text())
        self.assertIn('Written by `python3 tools/target_cases.py remote macos-arm64 REPORT --record`', path.read_text())
        self.assertFalse((self.root / 'tests/targets/macos-arm64.txt').exists())
        with patch.object(tc, 'check', return_value=0) as check:
            self.assertEqual(tc.main(['check', 'macos-arm64-written', str(self.report)]), 0)
        self.assertEqual(check.call_args.args, ('macos-arm64-written', str(self.report)))


class NativeProbes(unittest.TestCase):
    def verdict(self, statuses, code=1, target='linux-arm64', machine='aarch64'):
        def run(argv, *, env, **_):
            self.assertEqual(env['KOVA_PROBE_RELEASE'], 'kova')
            timings = Path(next(a for a in argv if a.startswith('--timings='))[len('--timings='):])
            timings.write_text('probe\tstatus\twall_s\tcpu_s\n' + ''.join(f'{n}\t{s}\t1\t1\n' for n, s in statuses.items()))
            # The runner skips what the probes' headers keep from this machine itself: nothing is named here.
            self.assertFalse([a for a in argv if a.startswith('--skip')])
            return unittest.mock.Mock(returncode=code)

        out = io.StringIO()
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, patch.object(tc.subprocess, 'run', run), \
                patch.object(platform, 'machine', return_value=machine), patch('sys.stdout', out):
            ok = tc.native_probes(target, tc.NATIVE[target], [], 'kova', Path(tmp))
            return ok, out.getvalue()

    def test_an_unknown_failure_or_a_missing_tool_fails_and_a_known_failure_shows(self):
        statuses = {'paired-c-abi': 'passed', 'frame-sharing': 'skipped', 'broken': 'failed', 'old-bug': 'failed'}
        with patch.dict(tc.NATIVE['linux-arm64'].known_probe_failures, {'old-bug': 'its bug', 'fixed': 'another'}):
            ok, text = self.verdict(statuses)
            self.assertFalse(ok)
            self.assertIn('target probes: linux-arm64: 1 passed, 2 failed (1 known), 1 skipped by their headers, '
                          '0 skipped for a missing tool; paired-c-abi: passed', text)
            self.assertIn('FAIL probe broken', text)
            self.assertIn('known failure: probe old-bug: its bug', text)
            self.assertTrue(self.verdict({**statuses, 'broken': 'passed', 'fixed': 'passed'})[0])
            self.assertIn('note: probe fixed passes', self.verdict({'fixed': 'passed'}, 0)[1])
            ok, text = self.verdict({'needs-tool': 'skipped'}, 0)
            self.assertFalse(ok)
            self.assertIn('FAIL probe needs-tool: skipped for a missing tool', text)

    def test_the_arm64_lanes_skip_the_probes_their_headers_call_x86_64_only(self):
        # frame-sharing says `# x86-64-only` in its header; nothing in this file names it.
        self.assertTrue(self.verdict({'paired-c-abi': 'passed', 'frame-sharing': 'skipped'}, 0)[0])
        # On x86-64 it runs: skipped, it is a missing tool.
        ok, text = self.verdict({'frame-sharing': 'skipped'}, 0, machine='x86_64')
        self.assertFalse(ok)
        self.assertIn('FAIL probe frame-sharing: skipped for a missing tool', text)

    def test_the_macos_lane_skips_the_probes_their_headers_call_linux_only(self):
        # epoll-signal says `# linux-only` in its header; nothing in this file names it.
        statuses = {'paired-c-abi': 'passed', 'epoll-signal-release': 'skipped', 'epoll-multi-ordered': 'skipped'}
        with patch.object(sys, 'platform', 'darwin'):
            ok, text = self.verdict(statuses, 0, 'macos-arm64')
        self.assertFalse(ok)
        self.assertIn('1 passed, 0 failed (0 known), 1 skipped by their headers, 1 skipped for a missing tool',
                      text)
        self.assertIn('FAIL probe epoll-multi-ordered: skipped for a missing tool', text)
        # On Linux nothing is Linux only: a skipped epoll-signal is a missing tool.
        self.assertFalse(self.verdict({'epoll-signal-release': 'skipped'}, 0)[0])

    def test_every_known_failure_names_a_probe(self):
        sys.path.insert(0, str(tc.ROOT / 'tests/probes'))
        import run
        root = tc.ROOT / 'tests/probes'
        probes = run.discover(root, None, listing=True)
        for native in tc.NATIVE.values():
            run.skips([f'{name}: {why}' for name, why in native.known_probe_failures.items()], probes, root)


def lane_output(returncode=0, stdout=''):
    """A stand-in for `run_streamed` whose command writes `stdout` and exits with `returncode` (both may be changed
    between calls)."""
    mock = unittest.mock.Mock()

    def run(command, take):
        for line in mock.stdout.splitlines():
            take(line)
        return mock.returncode
    mock.side_effect, mock.stdout, mock.returncode = run, stdout, returncode
    return mock


class Remote(unittest.TestCase):
    def test_an_unreachable_mac_is_not_run(self):
        ran = lane_output(returncode=75, stdout='')
        out = io.StringIO()
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, patch.object(tc, 'run_streamed', ran), \
                patch('sys.stdout', out):
            self.assertEqual(tc.remote('linux-arm64-16k', Path(tmp) / 'report.jsonl'), 75)
        self.assertIn('target cases: linux-arm64-16k: not run', out.getvalue())

    def test_a_kernel_of_another_page_size_fails(self):
        host = 'target host: lima-kova-arm64, Linux 7.3.8-300.fc45.aarch64 aarch64, 4096-byte pages\n'
        ran = lane_output(returncode=0, stdout=host + tc.ROW + 'linux-arm64 ' + json.dumps({'case': 'a', 'status': 'pass'}) + '\n')
        out = io.StringIO()
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, patch.object(tc, 'run_streamed', ran), \
                patch('sys.stdout', out):
            self.assertEqual(tc.remote('linux-arm64-16k', Path(tmp) / 'report.jsonl'), 1)
        self.assertIn('FAIL: the lane on linux-arm64-16k ran on no kernel with 16384-byte pages', out.getvalue())


    def test_the_mac_lane_checks_no_page_size_judges_each_pass_apart_and_records_when_asked(self):
        a, b = (json.dumps({'case': name, 'status': 'pass'}) for name in 'ab')
        ran = lane_output(returncode=0, stdout='target host: mac, Darwin 27.2.0 arm64, 16384-byte pages\n'
                                 f'{tc.ROW}macos-arm64 {a}\n{tc.ROW}macos-arm64-written {b}\n'
                                 f'{tc.ROW}macos-arm64-checked-heap {a}\n')
        out = io.StringIO()
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, \
                patch.object(tc, 'run_streamed', ran) as run, \
                patch.object(tc, 'check', return_value=0) as check, patch('sys.stdout', out):
            report = Path(tmp) / 'cases.jsonl'
            self.assertEqual(tc.remote('macos-arm64', report, tls=True, record=True, first=True), 0)
            self.assertEqual(report.read_text(), a + '\n')
            self.assertEqual((Path(tmp) / 'cases-written.jsonl').read_text(), b + '\n')
            self.assertEqual((Path(tmp) / 'cases-checked-heap.jsonl').read_text(), a + '\n')
        self.assertEqual(run.call_args.args[0][2:5], ['--host', 'macos', '--at'])
        self.assertIn('--first', run.call_args.args[0])
        self.assertEqual(run.call_args.args[0][-3:], ['native', 'macos-arm64', '--tls'])
        self.assertEqual([c.args for c in check.call_args_list],
                         [('macos-arm64', report), ('macos-arm64-written', Path(tmp) / 'cases-written.jsonl'),
                          ('macos-arm64-checked-heap', Path(tmp) / 'cases-checked-heap.jsonl')])
        self.assertEqual(check.call_args.kwargs, {'record': True, 'new_ok': False, 'scope': None, 'sampled': False})
        self.assertNotIn(tc.ROW, out.getvalue())
        # A pass that wrote no rows fails the lane.
        ran.stdout = f'{tc.ROW}macos-arm64 {a}\n'
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, patch.object(tc, 'run_streamed', ran), \
                patch.object(tc, 'check', return_value=0), patch('sys.stdout', out):
            self.assertEqual(tc.remote('macos-arm64', Path(tmp) / 'cases.jsonl'), 1)
        self.assertIn('FAIL: the lane on macos-arm64 wrote no case rows for macos-arm64-written', out.getvalue())

    def test_each_line_goes_out_as_it_comes_and_a_pass_is_judged_when_its_time_follows_its_rows(self):
        a = json.dumps({'case': 'a', 'status': 'pass'})
        # Cut short (a cap's exit 124) in the written pass: the ordinary pass, timed, was judged as it ended.
        ran = lane_output(124, f'target host: mac, Darwin 27.2.0 arm64, 16384-byte pages\n'
                               f'{tc.ROW}macos-arm64 {a}\n'
                               'target times: macos-arm64: cases: 600 s wall, 1700 s CPU\n'
                               'cases: the run stopped before its last case: Interrupted\n')
        out = io.StringIO()

        def check(ratchet, path, **_):
            print(f'judged {ratchet}: {path.read_text().strip()}', file=out)
            return 0
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, patch.object(tc, 'run_streamed', ran), \
                patch.object(tc, 'check', check), patch('sys.stdout', out):
            self.assertEqual(tc.remote('macos-arm64', Path(tmp) / 'cases.jsonl'), 1)
        self.assertEqual(out.getvalue().splitlines(), [
            'target host: mac, Darwin 27.2.0 arm64, 16384-byte pages',
            'target times: macos-arm64: cases: 600 s wall, 1700 s CPU',
            f'judged macos-arm64: {a}',
            'cases: the run stopped before its last case: Interrupted',
            'FAIL: the lane on macos-arm64 wrote no case rows for macos-arm64-written (exit 124)',
            'FAIL: the lane on macos-arm64 wrote no case rows for macos-arm64-checked-heap (exit 124)'])

    def test_output_cut_off_mid_row_fails_the_lane_in_one_line(self):
        host = 'target host: lima-kova-arm64, Linux 7.3.8-300.fc45.aarch64 aarch64, 4096-byte pages\n'
        a = json.dumps({'case': 'a', 'status': 'pass'})
        ran = lane_output(returncode=137, stdout=f'{host}{tc.ROW}linux-arm64 {a}\n{tc.ROW}linux-arm64 {a[:9]}')
        out = io.StringIO()
        check = functools.partial(tc.check, out=out)
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, patch.object(tc, 'run_streamed', ran), \
                patch.object(tc, 'check', check), patch('sys.stdout', out):
            self.assertEqual(tc.remote('linux-arm64', Path(tmp) / 'report.jsonl'), 1)
        self.assertIn("is cut off: line 2 is no whole row (`{\"case\": `)", out.getvalue())
        self.assertNotIn('Traceback', out.getvalue())


class Filter(unittest.TestCase):
    def test_a_word_selects_cases_by_substring_and_probes_by_prefix_and_one_that_selects_neither_is_refused(self):
        cases, probes, scope = tc.split_filter(['checked_scalars', 'cli-add', 'checked-heap'])
        self.assertEqual(cases, ['checked_scalars'])
        self.assertEqual(probes, ['cli-add', 'checked-heap'])
        self.assertIn('checked_scalars', scope)
        self.assertFalse({'cli-add', 'err_c_numbers'} & scope)
        with self.assertRaisesRegex(ValueError, 'no case and no native probe matches zzz9, =checked_scalar: for cases, '):
            tc.split_filter(['checked_scalars', 'zzz9', '=checked_scalar'])

    def test_a_word_takes_the_forms_of_fasts_filter_and_passes_each_case_on_by_its_whole_name(self):
        name, subject = 'fs_create_mode', 'effects'
        self.assertEqual(tc.split_filter([name])[2], {name, 'err_fs_create_mode'})  # a substring: a longer name too
        for word in (f'={name}', f'{subject}/{name}', f'tests/cases/{subject}/{name}/'):
            with self.subTest(word=word):
                self.assertEqual(tc.split_filter([word]), ([f'={name}'], [], {name}))

    def test_a_filtered_remote_run_passes_its_words_and_judges_only_the_selected_cases(self):
        a = json.dumps({'case': 'a', 'status': 'pass'})
        ran = lane_output(returncode=0, stdout=''.join(f'{tc.ROW}{p.ratchet} {a}\n'
                                                              for p in tc.NATIVE['macos-arm64'].passes))
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, \
                patch.object(tc, 'run_streamed', ran) as run, \
                patch.object(tc, 'check', return_value=0) as check, patch('sys.stdout', io.StringIO()):
            self.assertEqual(tc.remote('macos-arm64', Path(tmp) / 'r.jsonl', selected=(['a'], ['p'], {'a'})), 0)
            self.assertEqual(run.call_args.args[0][-3:], ['native', 'macos-arm64', '--filter=a,p'])
            self.assertEqual([c.kwargs['scope'] for c in check.call_args_list], [{'a'}] * 3)
            # Probes alone: no pass has rows, and none is missing.
            ran.stdout = ''
            check.reset_mock()
            self.assertEqual(tc.remote('macos-arm64', Path(tmp) / 'r.jsonl', selected=([], ['p'], set())), 0)
            check.assert_not_called()

    def test_a_sampled_remote_run_asks_native_for_it_and_judges_each_pass_on_its_sample(self):
        a = json.dumps({'case': 'a', 'status': 'pass'})
        ran = lane_output(returncode=0, stdout=''.join(f'{tc.ROW}{p.ratchet} {a}\n'
                                                       for p in tc.NATIVE['macos-arm64'].passes))
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, \
                patch.object(tc, 'run_streamed', ran) as run, patch.object(tc, 'case_paths', return_value={}), \
                patch.object(tc, 'pass_sample', lambda p, _: {'a', p.part}), \
                patch.object(tc, 'check', return_value=0) as check, patch('sys.stdout', io.StringIO()):
            self.assertEqual(tc.remote('macos-arm64', Path(tmp) / 'r.jsonl', sampled=True), 0)
        self.assertEqual(run.call_args.args[0][-3:], ['native', 'macos-arm64', '--sample'])
        self.assertEqual([(c.kwargs['scope'], c.kwargs['sampled']) for c in check.call_args_list],
                         [({'a', p.part}, True) for p in tc.NATIVE['macos-arm64'].passes])
        with patch('sys.stderr', io.StringIO()) as err, self.assertRaises(SystemExit):
            tc.main(['remote', 'macos-arm64', 'r.jsonl', '--sample', '--filter=checked_scalars'])
        self.assertIn('--sample and --filter: one or the other', err.getvalue())

    def test_a_lane_runs_in_place_on_its_own_machine(self):
        for target, page, lane in (('linux-arm64', 4096, 'linux-arm64'), ('linux-arm64', 16384, 'linux-arm64-16k'),
                                   ('macos-arm64', 16384, 'macos-arm64'), ('linux-arm64', 65536, None),
                                   ('linux-x86_64', 4096, None)):
            self.assertEqual(tc.in_place_lane(target, page), lane, (target, page))

    def test_on_its_own_machine_the_lane_runs_native_in_place_where_nothing_is_out_of_reach(self):
        ran = lane_output(returncode=tc.NOT_RUN, stdout='')
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, patch.object(tc, 'IN_PLACE_LANE', 'macos-arm64'), \
                patch.object(tc.os, 'cpu_count', return_value=3), \
                patch.object(tc, 'run_streamed', ran) as run, patch('sys.stdout', io.StringIO()):
            self.assertEqual(tc.remote('macos-arm64', Path(tmp) / 'r.jsonl', first=True), 1)
            self.assertEqual(run.call_args.args[0], [sys.executable, 'tools/target_cases.py', 'native', 'macos-arm64',
                                                     '--jobs=3'])
            self.assertEqual(tc.remote('linux-arm64', Path(tmp) / 'r.jsonl'), tc.NOT_RUN)
            self.assertIn('tools/remote_run.py', run.call_args.args[0][1])

    def test_the_whole_lane_runs_only_from_the_main_checkout(self):
        with patch.object(tc, 'main_checkout', return_value=False), patch.object(tc, 'remote') as remote, \
                patch('sys.stderr', io.StringIO()) as err:
            with self.assertRaises(SystemExit):
                tc.main(['remote', 'macos-arm64', 'r.jsonl', '--record'])
            self.assertIn('the whole lane runs only from the main checkout', err.getvalue())
            with self.assertRaises(SystemExit):
                tc.main(['native', 'macos-arm64'])
            remote.assert_not_called()
            tc.main(['remote', 'macos-arm64', 'r.jsonl', '--filter=checked_scalars'])
            self.assertEqual(remote.call_args.kwargs['selected'][0], ['checked_scalars'])


class Native(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch.object(tc, 'compiler', return_value=('digest', 'compiler: target')))
        self.enterContext(patch.object(tc, 'verify_compilers'))
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory(dir='/var/tmp')))
        self.kova = self.root / 'kova'
        self.kova.touch()
        self.enterContext(patch.object(tc, 'DEV_COMPILER', self.kova))

    def test_without_a_built_compiler_the_lane_fails_and_says_what_builds_one(self):
        self.kova.unlink()
        with patch('sys.stdout', io.StringIO()) as out:
            self.assertEqual(tc.run_native('macos-arm64', jobs=1), 1)
        self.assertIn('python3 tools/dev_compiler.py', out.getvalue())

    def test_the_package_tests_must_all_be_listed_run_and_pass(self):
        import cread
        import verify_switch
        source = self.root / 'src'
        source.mkdir(parents=True)
        (source / 'sdk.test.kova').write_text('test "one" {\n}\n\ntest "two" {\n}\n')
        runtime = self.root / 'install/bin/kova-runtime'
        runtime.mkdir(parents=True)
        (self.root / 'kova-runtime').symlink_to(runtime)
        rows = ['src/sdk.test.kova: one', 'src/sdk.test.kova: two']
        passed = ['pass  src/sdk.test.kova "one"', 'pass  src/sdk.test.kova "two"', '2 tests: 2 passed, 0 failed']

        def verdict(listed=rows, lines=passed, code=0):
            def run(argv, *, env, **_):
                self.assertEqual(env['KOVA_SELFHOST_RUNTIME_BIN'], 'bin')
                text = listed if '--list' in argv else lines
                return unittest.mock.Mock(returncode=0 if '--list' in argv else code, stdout=''.join(f'{line}\n' for line in text))

            with (patch.object(tc, 'ROOT', self.root), patch.object(tc.subprocess, 'run', run),
                  patch.object(verify_switch, 'runtime', return_value={'KOVA_SELFHOST_RUNTIME_BIN': 'bin'}),
                  patch.object(cread, 'compiler_env', return_value={}), patch.object(cread, 'tool_env', lambda env: env),
                  patch('sys.stdout', io.StringIO()) as out):
                return tc.native_units('macos-arm64', self.kova), out.getvalue().splitlines()[-1]

        self.assertEqual(verdict(), (True, 'target units: macos-arm64: passed'))
        for change in (dict(listed=rows[:1]), dict(listed=[]), dict(lines=passed[1:]), dict(code=1),
                       dict(lines=['FAIL  src/sdk.test.kova "one"', *passed[1:]])):
            with self.subTest(change):
                ok, line = verdict(**change)
                self.assertFalse(ok)
                self.assertIn('target units: macos-arm64: FAIL: ', line)

    def test_build_pairs_need_every_comparisons_own_line(self):
        def verdict(*bad, code=0):
            def run(argv, *, env, **_):
                live = env.get('KOVA_SELFHOST_STD_SOURCE') == str(tc.ROOT / 'lib/std')
                line = f'program pairs: {"live" if live else "installed"} std passed'
                return unittest.mock.Mock(returncode=code, stdout='' if line in bad else f'x passed\n{line}\n')

            with patch.object(tc.subprocess, 'run', run), patch.dict('os.environ', clear=True), \
                    patch('sys.stdout', io.StringIO()) as out:
                return tc.native_pairs('linux-arm64', self.kova, tc.build_pairs(tc.ROOT)), out.getvalue().splitlines()[-1]

        self.assertEqual(verdict(), (True, 'target pairs: linux-arm64: passed'))
        for label, line in (('programs', 'program pairs: installed std passed'),
                            ('programs-live', 'program pairs: live std passed')):
            self.assertEqual(verdict(line), (False, f'target pairs: linux-arm64: FAIL: {label}: exit 0'))
        self.assertFalse(verdict(code=1)[0])

    def test_reuse_lanes_run_once_a_command_reuses(self):
        self.assertEqual(tc.reuse_lanes(), [])
        with patch.object(reuse, 'USED_BY', ('check',)):
            quick, long = tc.reuse_lanes(), tc.reuse_lanes(long=True)
        self.assertEqual([args for _, _, args, *_ in quick], [tc.REUSE_QUICK])
        modes = [mode.partition('=')[0] for _, _, args, *_ in quick + long for mode in args if not mode.startswith('--')]
        self.assertEqual({'directed', *modes}, {*reuse.MODES, *reuse.PROOFS})

    def test_every_mode_of_the_order_lane_runs_somewhere(self):
        modes = {mode.partition('=')[0] for args in (tc.ORDERS_QUICK, *(args for _, _, args, *_ in tc.order_lanes()))
                 for mode in args if not mode.startswith('--')}
        self.assertEqual(modes, set(orders.MODES))

    def test_a_candidate_runs_every_part(self):
        candidate = self.root / 'candidate'
        candidate.touch()
        calls = []

        def run(argv, **options):
            calls.append((list(map(str, argv)), options))
            for arg in argv:
                if str(arg).startswith('--report='):
                    Path(arg.split('=', 1)[1]).write_text('{}\n')
            return unittest.mock.Mock(returncode=0)

        for target, units in (('macos-arm64', [('macos-arm64', candidate)]), ('linux-arm64', [])):
            calls.clear()
            with (self.subTest(target), patch.object(tc.subprocess, 'run', run), patch('sys.stdout', io.StringIO()),
                  patch.dict('os.environ', KOVA_SELFHOST_RUNTIME_BIN='/install/bin'),
                  patch.object(tc, 'native_units', return_value=True) as package,
                  patch.object(tc, 'native_pairs', return_value=True) as pairs,
                  patch.object(tc, 'native_probes', return_value=True) as probes,
                  patch.object(tc, 'native_tls', return_value=True) as tls):
                self.assertEqual(tc.run_native(target, jobs=1, tls=True, candidate=candidate), 0)
                passes = [argv for argv, _ in calls if str(tc.ROOT / 'tools/gate/check_cases.py') in argv]
                self.assertEqual(len(passes), len(tc.NATIVE[target].passes))
                self.assertEqual([c.args for c in package.call_args_list], units)
                self.assertEqual([c.args for c in pairs.call_args_list],
                                 [(target, candidate, [*tc.build_pairs(tc.ROOT)])] if target == 'linux-arm64' else [])
                self.assertEqual(sum(str(candidate) in argv for argv, _ in calls), len(passes) + 1)  # and difftest
                self.assertEqual(tls.call_args.args[-1], str(candidate))
                self.assertEqual(probes.call_args.args[3], str(candidate))
                self.assertEqual([c.args for c in tc.compiler.call_args_list[-2:]],
                                 [(candidate, 'candidate'), (candidate.with_name('kova-threads'), 'candidate-threaded')])

    def test_a_candidate_runs_only_in_place(self):
        with patch('sys.stderr', io.StringIO()) as err, patch.object(tc, 'main_checkout', return_value=True), \
                self.assertRaises(SystemExit):
            tc.main(['remote', 'macos-arm64', 'r.jsonl', '--kova', '/install/bin/kova'])
        self.assertIn("only on the lane's own machine", err.getvalue())

    def test_a_filtered_run_passes_its_words_on_and_runs_no_difftest_or_package_tests(self):
        argvs = []

        def run(argv, **_):
            argvs.append([str(a) for a in argv])
            report = next((a for a in argv if str(a).startswith('--report=')), None)
            if report:
                Path(report[len('--report='):]).write_text(json.dumps({'case': 'a', 'status': 'pass'}) + '\n')
            return unittest.mock.Mock(returncode=0)

        with patch.object(tc.subprocess, 'run', run), patch.object(tc, 'native_probes', return_value=True) as probes, \
                patch.object(tc, 'native_units') as units, patch('sys.stdout', io.StringIO()):
            self.assertEqual(tc.run_native('macos-arm64', jobs=1, selected=(['a'], ['p'], {'a'})), 0)
        runs = [argv for argv in argvs if '--filter=a' in argv]
        self.assertEqual(len(runs), len(tc.NATIVE['macos-arm64'].passes))
        self.assertEqual(probes.call_args.args[-1], ['p'])
        units.assert_not_called()
        self.assertFalse([argv for argv in argvs if any(Path(a).stem == 'difftest' for a in argv)])

    def test_a_sampled_run_gives_each_pass_exactly_its_sample_and_runs_the_rest_whole(self):
        ran = {}

        def run(argv, **_):
            argv = [str(a) for a in argv]
            report = next((a for a in argv if a.startswith('--report=')), None)
            if report:
                cases = argv[argv.index(str(self.kova)) + 1]
                ran[Path(report).stem] = (cases, [a for a in argv if a.startswith('--filter=')])
                Path(report[len('--report='):]).write_text(json.dumps({'case': 'a', 'status': 'pass'}) + '\n')
            elif any(Path(a).stem == 'difftest' for a in argv):
                ran['difftest'] = 'whole'
            return unittest.mock.Mock(returncode=0)

        # Each case by its whole name: `b` alone, never also a longer name that contains it.
        picks = {'cases': {'b', 'a'}, 'cases-written': {'c'}, 'cases-checked-heap': {'a'}}
        with patch.object(tc.subprocess, 'run', run), patch.object(tc, 'case_paths', return_value={}), \
                patch.object(tc, 'pass_sample', lambda p, _: picks[p.part]), \
                patch.object(tc, 'native_probes', return_value=True) as probes, \
                patch.object(tc, 'native_units', return_value=True) as units, patch('sys.stdout', io.StringIO()):
            self.assertEqual(tc.run_native('macos-arm64', jobs=1, sampled=True), 0)
        # A copy outside the checkout, whose manifest a case without its own would find.
        cases = ran['report'][0]
        self.assertFalse(Path(cases).is_relative_to(tc.ROOT))
        self.assertEqual(ran, {'report': (cases, ['--filter==a,=b']), 'report-written': (cases, ['--filter==c']),
                               'report-checked-heap': (cases, ['--filter==a']), 'difftest': 'whole'})
        units.assert_called_once()
        self.assertEqual(probes.call_args.args[-1], ())  # every probe

    def test_each_part_prints_its_wall_and_cpu_as_it_ends_a_case_pass_after_its_rows(self):
        a = json.dumps({'case': 'a', 'status': 'pass'})

        def run(argv, **_):
            report = next((a for a in argv if str(a).startswith('--report=')), None)
            if report:
                Path(report[len('--report='):]).write_text(a + '\n')
            return unittest.mock.Mock(returncode=0)

        out = io.StringIO()
        with patch.object(tc.subprocess, 'run', run), patch.object(tc, 'native_probes', return_value=True), \
                patch.object(tc, 'native_units', return_value=True), patch.object(tc, 'native_tls', return_value=True), \
                patch('sys.stdout', out):
            self.assertEqual(tc.run_native('macos-arm64', jobs=1, tls=True), 0)
        lines = [line[len(tc.TIMES):].split(': ')[1] if line.startswith(tc.TIMES) else 'row ' + line.split()[2]
                 for line in out.getvalue().splitlines() if line.startswith((tc.TIMES, tc.ROW))]
        self.assertEqual(lines, ['row macos-arm64', 'cases', 'row macos-arm64-written', 'cases-written',
                                 'row macos-arm64-checked-heap', 'cases-checked-heap', 'probes', 'difftest', 'units',
                                 'tls-suites'])
        self.assertRegex(out.getvalue(), r'target times: macos-arm64: cases: \d+ s wall, \d+ s CPU\n')

    def test_a_report_the_case_runner_left_mid_row_is_not_forwarded_and_fails(self):
        a = json.dumps({'case': 'a', 'status': 'pass'})

        def run(argv, **_):
            report = next((a for a in argv if str(a).startswith('--report=')), None)
            if report:  # the runner aborted (exit 1, as when cases fail) after one buffer of its report
                Path(report[len('--report='):]).write_text(a + '\n' + a[:9])
            return unittest.mock.Mock(returncode=1 if report else 0)

        out = io.StringIO()
        with patch.object(tc.subprocess, 'run', run), patch.object(tc, 'native_probes', return_value=True), \
                patch.object(tc, 'native_pairs', return_value=True), patch('sys.stdout', out):
            self.assertEqual(tc.run_native('linux-arm64', jobs=1), 1)
        self.assertIn('target cases: linux-arm64: FAIL: the case runner stopped mid-report (exit 1; its error is above): '
                      'its last row is cut off', out.getvalue())
        self.assertNotIn(tc.ROW, out.getvalue())


if __name__ == '__main__':
    unittest.main()
