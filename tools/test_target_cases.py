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


class Exceptions(unittest.TestCase):
    def test_named_refusals_must_still_decline_for_the_same_reason(self):
        expected = tc.parse_exceptions('refuse a b: error[not-supported]: x')
        for status, count in [('decline', 0), ('pass', 1), ('fail', 1)]:
            report = rows(a='decline', b=status)
            self.assertEqual(len(tc.judge('android-arm64', report, expected, set(report))), count)
        self.assertTrue(tc.judge('android-arm64', rows(c='decline'), expected, {'c'}))

    def test_ios_exception_requires_the_single_expected_failure(self):
        expected = tc.parse_exceptions('fail a: run: closed pipe')
        for status, reason, count, ok in [('pass', None, 0, False), ('fail', None, 0, False),
                                          ('fail', 'run: cut', 1, False), ('fail', 'run: closed pipe', 2, False),
                                          ('fail', 'run: closed pipe', 1, True)]:
            report = rows(a=status)
            report['a']['written_static'] = dict(mismatch=reason, actions=dict(failed=count))
            self.assertEqual(not tc.judge('ios-arm64', report, expected, {'a'}), ok)

    def test_only_exceptions_with_reasons(self):
        exceptions = tc.parse_exceptions('# header\nfail c: no traces yet\neither d: depends on permissions\n')
        self.assertEqual(exceptions.names(), {'c', 'd'})
        for bad in ('fail c', 'c', 'qemu c: why\nfail c: why', 'decline', 'either : why'):
            with self.assertRaises(ValueError, msg=bad):
                tc.parse_exceptions(bad)

    def test_a_page_has_exceptions_and_no_lane_on_a_machine(self):
        self.assertIn('browser-wasm', tc.PASSES)
        self.assertNotIn('browser-wasm', {**tc.NATIVE, **tc.REMOTE_LANES})
        *_, script = tc.TARGETS['browser-wasm'].split()
        self.assertTrue(Path(script).is_file())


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
        self.paths = {name: self.root / name for name in 'abc'}
        for case in self.paths.values():
            case.mkdir()
            (case / 'runs.txt').write_text('main\n')
            (case / 'expected.txt').write_text('exit: 0\n\nrun: main\nexit: 0\n')
        patch.object(tc, 'case_paths', return_value=self.paths).start()
        (self.root / 'tests/targets').mkdir(parents=True)
        self.path = self.root / 'tests/targets/linux-arm64.txt'
        self.path.write_text('fail c: why\n')
        self.report = self.root / 'report.jsonl'

    def check(self, report, target='linux-arm64', **kwargs):
        self.report.write_text(''.join(json.dumps(row) + '\n' for row in report.values()))
        out = io.StringIO()
        return tc.check(target, self.report, out=out, **kwargs), out.getvalue()

    def test_unlisted_passes_need_no_edit_and_stale_exceptions_fail(self):
        self.assertEqual(self.check(rows(a='pass', b='pass', c='fail'))[0], 0)
        self.assertIn('delete', self.check(rows(a='pass', b='pass', c='pass'))[1])
        del self.paths['c']
        self.assertIn('delete', self.check(rows(a='pass'), scope={'a'})[1])

    def test_a_shard_cannot_lose_a_row_or_skip_a_program(self):
        self.assertEqual(self.check(rows(unknown='pass'), scope={'unknown'})[0], 1)
        for report in (rows(a='pass'), rows(a='pass', b='not-run'), rows(a='pass', b='fail'),
                       rows(a='pass', b='invalid'), rows(a='pass', b='pass', c='fail')):
            self.assertEqual(self.check(report, scope={'a', 'b'})[0], 1)
        (self.paths['b'] / 'needs.txt').write_text('targets: macos-arm64\n')
        self.assertEqual(self.check(rows(a='pass', b='not-run'), scope={'a', 'b'}, sampled=True)[0], 0)
        (self.paths['b'] / 'needs.txt').write_text('tools: missing\n')
        self.assertEqual(self.check(rows(a='pass', b='not-run'), scope={'a', 'b'})[0], 1)

    def test_the_plan_uses_the_remote_hosts_snapshot_and_devices(self):
        case = self.paths['a']
        mac = tc.PASSES['macos-arm64-written']
        (case / 'expected-macos.txt').write_text('# no execution here\nexit: 0\n')
        self.assertFalse(tc.runnable(mac, case))
        (case / 'expected-macos.txt').unlink()
        self.assertTrue(tc.runnable(mac, case))
        (case / 'runs.txt').write_text('main > /dev/full\n')
        (case / 'expected.txt').write_text('exit: 0\n\nrun: main > /dev/full\nexit: 1\n')
        self.assertFalse(tc.runnable(mac, case))
        self.assertFalse(tc.runnable(tc.PASSES['windows-x86_64'], case))
        self.assertTrue(tc.runnable(tc.PASSES['linux-arm64'], case))

    def test_duplicate_or_unterminated_row(self):
        row = json.dumps(rows(a='pass')['a'])
        for text in (row, (row + '\n') * 2):
            self.report.write_text(text)
            self.assertEqual(tc.check('linux-arm64', self.report, scope={'a'}, out=io.StringIO()), 1)

    def test_a_report_cut_off_mid_row_fails_in_one_line(self):
        whole = ''.join(json.dumps(row) + '\n' for row in rows(a='pass', b='pass').values())
        for cut in (whole[:-10], whole + '{"case": "c"}\n', whole + '[1]\n'):
            self.report.write_text(cut)
            out = io.StringIO()
            self.assertEqual(tc.check('linux-arm64', self.report, qemu=True, out=out), 1)
            self.assertEqual(out.getvalue().count('\n'), 1, out.getvalue())
            self.assertIn(f'FAIL: linux-arm64: {self.report} is cut off: line ', out.getvalue())

    def test_qemu_exceptions_must_pass_natively_and_either_still_has_to_run(self):
        self.path.write_text('qemu a: library missing\neither b: depends on permissions\n')
        for status in ('pass', 'fail'):
            self.assertEqual(self.check(rows(a='pass', b=status), scope='ab')[0], 0)
            self.assertEqual(self.check(rows(a='fail', b=status), scope='ab', qemu=True)[0], 0)
        self.assertEqual(self.check(rows(a='fail'), scope='a')[0], 1)
        self.assertIn('delete', self.check(rows(a='pass'), scope='a', qemu=True)[1])
        for status in ('not-run', 'decline'):
            self.assertEqual(self.check(rows(b=status), scope='b')[0], 1)

    def test_declines_on_linux_need_both_a_qemu_exception_and_a_cause(self):
        self.path.write_text('qemu a: library missing\ndecline error[not-supported]: x\n')
        self.assertEqual(self.check(rows(a='decline'), scope='a', qemu=True)[0], 0)
        self.assertEqual(self.check(rows(a='decline'), scope='a')[0], 1)
        self.assertEqual(self.check(rows(b='decline'), scope='b', qemu=True)[0], 1)
        self.path.write_text('qemu a: library missing\n')
        self.assertIn('decline error[not-supported]: x', self.check(rows(a='decline'), scope='a', qemu=True)[1])

    def test_declines_match_the_stated_limit_not_the_case_or_caller(self):
        self.path.with_name('browser-wasm.txt').write_text('decline a page has no files\n')
        report = rows(a='decline')
        report['a']['first_blocker'] = "x:1:1: error[target-lacks]: `fs::stat` isn't available on `browser-wasm`: a page has no files"
        self.assertEqual(self.check(report, 'browser-wasm', scope='a')[0], 0)
        report['a']['blockers'] = [report['a']['first_blocker'], "c.h:1:1: error[c-header]: 'other.h' not found"]
        self.assertIn("FAIL a: decline error[c-header]: 'other.h' not found", self.check(report, 'browser-wasm', scope='a')[1])

    def test_a_browser_sample_or_full_run_cannot_decline_every_build(self):
        self.path.with_name('browser-wasm.txt').write_text('decline error[not-supported]: x\n')
        report = rows(a='decline', b='decline', c='decline')
        for options in ({}, dict(scope={'a', 'b', 'c'}, sampled=True)):
            status, text = self.check(report, 'browser-wasm', **options)
            self.assertEqual(status, 1)
            self.assertIn('0 passed, 3 declined', text)
            self.assertIn('must pass more cases', text)
        self.assertEqual(self.check(rows(a='pass', b='pass', c='decline'), 'browser-wasm')[0], 0)

    def test_a_case_refused_for_a_tool_this_host_lacks_is_not_run_not_failed(self):
        refused = 'error[not-supported]: a program with C for linux-arm64 builds with Clang, and there is no `clang` on the PATH: install Clang'
        report = {'a': {'case': 'a', 'status': 'decline', 'first_blocker': refused}, 'c': {'case': 'c', 'status': 'fail'}}
        status, text = self.check(report, scope='ac', missing=['clang'])
        self.assertEqual(status, 0, text)
        self.assertIn("not run: 1 case(s) build with `clang`, which isn't on the PATH here: a", text)
        self.assertIn('FAIL a:', self.check(report, scope='ac', missing=['ld.lld'])[1])

    def test_the_cross_c_tools_follow_cc_as_kova_does(self):
        self.assertEqual(tc.cross_c_tools({}), ['clang', 'ld.lld'])
        self.assertEqual(tc.cross_c_tools({'CC': '/opt/llvm/bin/clang-21 -O1'}), ['/opt/llvm/bin/clang-21', 'ld.lld'])
        self.assertEqual(tc.cross_c_tools({'CC': 'ccache gcc'}), ['clang', 'ld.lld'])
        self.assertEqual(tc.missing_cross_c_tools(env={'PATH': self.tmp.name}), ['clang', 'ld.lld'])
        self.assertEqual(tc.missing_cross_c_tools('browser-wasm', {'PATH': self.tmp.name}), ['emcc'])

    def test_an_absent_sdk_cannot_explain_a_missing_builtin_or_a_failed_test(self):
        self.path.with_name('browser-wasm.txt').write_text('')
        report = rows(a='decline', b='fail')
        report['a']['first_blocker'] = "c.h:1:1: error[c-header]: 'stdint.h' not found"
        report['b']['blockers'] = ["c.h:1:1: error[c-header]: 'unistd.h' not found"]
        status, text = self.check(report, 'browser-wasm', scope='ab', missing=['emcc'])
        self.assertEqual(status, 1)
        self.assertIn("FAIL a: decline error[c-header]: 'stdint.h' not found", text)
        self.assertIn('FAIL b:', text)
        self.assertNotIn('not run:', text)

    def test_a_missing_sdk_excuses_only_its_own_headers_and_compiler(self):
        self.path.with_name('browser-wasm.txt').write_text('decline a page has no files\n')
        files = "main.kova:2:4: error[target-lacks]: `fs::stat` isn't available on `browser-wasm`: a page has no files"
        header = "c.h:3:10: error[c-header]: 'unistd.h' not found"
        compiler = 'error[not-supported]: a program with C for a browser builds with Emscripten, and there is no `emcc` on the PATH'
        report = rows(a='decline', b='decline', c='decline')
        report['a'].update(first_blocker=files, blockers=[files, header])
        report['b']['first_blocker'] = compiler
        report['c']['first_blocker'] = files
        status, text = self.check(report, 'browser-wasm', scope='abc', missing=['emcc'])
        self.assertEqual(status, 0, text)
        self.assertIn('1 declined, 0 excepted, 0 failed, 2 not run', text)
        self.assertEqual(text.count('not run:'), 1)
        self.assertEqual(text.count('install Emscripten'), 1)
        self.assertIn(': a, b', text)
        self.assertIn("FAIL a: decline error[c-header]: 'unistd.h' not found", self.check(report, 'browser-wasm', scope='abc')[1])

        typo = "c.h:1:1: error[c-header]: 'uniistd.h' not found"
        report['a']['blockers'].append(typo)
        report['b']['first_blocker'] = typo
        for missing in ([], ['emcc']):
            status, text = self.check(report, 'browser-wasm', scope='abc', missing=missing)
            self.assertEqual(status, 1)
            for name in 'ab':
                self.assertIn(f"FAIL {name}: decline error[c-header]: 'uniistd.h' not found", text)

    def test_only_the_missing_sdk_verdict_checks_errors_after_the_first_refusal(self):
        self.path.with_name('browser-wasm.txt').write_text('decline a page has no files\n')
        files = "error[target-lacks]: `fs::stat` isn't available on `browser-wasm`: a page has no files"
        mistake = 'main.kova:2:5: error[type-mismatch]: x'
        report = rows(a='decline')
        report['a'].update(first_blocker=files, blockers=[files], later_errors=[mistake])
        self.assertEqual(self.check(report, 'browser-wasm', scope='a', missing=['emcc'])[0], 0)
        report['a']['blockers'].append("error[c-header]: 'unistd.h' not found")
        status, text = self.check(report, 'browser-wasm', scope='a', missing=['emcc'])
        self.assertEqual(status, 1)
        self.assertIn('FAIL a: ' + mistake, text)
        self.assertIn('1 failed, 0 not run', text)

    def test_a_named_failure_cannot_decline_for_a_generally_accepted_reason(self):
        self.path.with_name('browser-wasm.txt').write_text('fail a: wrong size\ndecline a page has no files\n')
        report = rows(a='decline')
        files = "error[target-lacks]: `fs::stat` isn't available on `browser-wasm`: a page has no files"
        report['a'].update(first_blocker=files, blockers=[files, "error[c-header]: 'unistd.h' not found"])
        status, text = self.check(report, 'browser-wasm', scope='a', missing=['emcc'])
        self.assertEqual(status, 1)
        self.assertIn('FAIL a: decline a page has no files', text)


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


    def test_the_mac_lane_checks_no_page_size_judges_each_pass_apart(self):
        a, b = (json.dumps({'case': name, 'status': 'pass'}) for name in 'ab')
        ran = lane_output(returncode=0, stdout='target host: mac, Darwin 27.2.0 arm64, 16384-byte pages\n'
                                 f'{tc.ROW}macos-arm64 {a}\n{tc.ROW}macos-arm64-written {b}\n'
                                 f'{tc.ROW}macos-arm64-checked-heap {a}\n')
        out = io.StringIO()
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, \
                patch.object(tc, 'run_streamed', ran) as run, \
                patch.object(tc, 'check', return_value=0) as check, patch('sys.stdout', out):
            report = Path(tmp) / 'cases.jsonl'
            self.assertEqual(tc.remote('macos-arm64', report, tls=True, first=True), 0)
            self.assertEqual(report.read_text(), a + '\n')
            self.assertEqual((Path(tmp) / 'cases-written.jsonl').read_text(), b + '\n')
            self.assertEqual((Path(tmp) / 'cases-checked-heap.jsonl').read_text(), a + '\n')
        self.assertEqual(run.call_args.args[0][2:5], ['--host', 'macos', '--at'])
        self.assertIn('--first', run.call_args.args[0])
        self.assertEqual(run.call_args.args[0][-3:], ['native', 'macos-arm64', '--tls'])
        self.assertEqual([c.args for c in check.call_args_list],
                         [('macos-arm64', report), ('macos-arm64-written', Path(tmp) / 'cases-written.jsonl'),
                          ('macos-arm64-checked-heap', Path(tmp) / 'cases-checked-heap.jsonl')])
        self.assertEqual(check.call_args.kwargs, {'scope': None, 'sampled': False})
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

        def check(exceptions, path, **_):
            print(f'judged {exceptions}: {path.read_text().strip()}', file=out)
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

    def test_remote_probes_request_the_other_systems_archives(self):
        for lane in tc.REMOTE_LANES:
            with self.subTest(lane=lane), patch.object(tc, 'IN_PLACE_LANE', None), \
                    patch.object(tc, 'run_streamed', lane_output(returncode=75, stdout='')) as run, \
                    tempfile.TemporaryDirectory() as tmp, patch('sys.stdout', io.StringIO()):
                mac = lane == 'macos-arm64'
                for selected, cross in ((None, True), ((['a'], [], {'a'}), False),
                                        (([], ['kept-programs-edits'], set()), False),
                                        (([], ['kept-programs'], set()), mac),
                                        (([], ['static-macho'], set()), not mac)):
                    tc.remote(lane, Path(tmp) / 'report.jsonl', selected=selected)
                    self.assertEqual('--cross' in run.call_args.args[0], cross)

    def test_a_filtered_remote_run_passes_its_words_and_judges_only_the_selected_cases(self):
        a = json.dumps({'case': 'a', 'status': 'pass'})
        ran = lane_output(returncode=0, stdout=''.join(f'{tc.ROW}{p.name} {a}\n'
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
        ran = lane_output(returncode=0, stdout=''.join(f'{tc.ROW}{p.name} {a}\n'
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
            self.assertEqual(tc.remote('macos-arm64', Path(tmp) / 'r.jsonl', first=True, fresh=789), 1)
            self.assertEqual(run.call_args.args[0], [sys.executable, 'tools/target_cases.py', 'native', 'macos-arm64',
                                                     '--fresh=789', '--jobs=3'])
            self.assertEqual(tc.remote('linux-arm64', Path(tmp) / 'r.jsonl'), tc.NOT_RUN)
            self.assertIn('tools/remote_run.py', run.call_args.args[0][1])

    def test_the_whole_lane_runs_only_from_the_main_checkout(self):
        with patch.object(tc, 'main_checkout', return_value=False), patch.object(tc, 'remote') as remote, \
                patch('sys.stderr', io.StringIO()) as err:
            with self.assertRaises(SystemExit):
                tc.main(['remote', 'macos-arm64', 'r.jsonl'])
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
                self.assertEqual(tc.run_native(target, jobs=1, tls=True, candidate=candidate, fresh=789), 0)
                diff, = [argv for argv, _ in calls if str(tc.ROOT / 'tools/difftest.py') in argv]
                self.assertIn('--fresh=789', diff)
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
