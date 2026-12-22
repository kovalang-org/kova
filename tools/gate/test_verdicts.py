"""Tests for gate lane selection and result validation."""

import ast
from contextlib import redirect_stdout
import io
from pathlib import Path
import json
import shlex
import sqlite3
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from batch import (ROOT, PYTHON_RUNNER, UNITTESTS, Gate, Step, Support, development_roles, OWNERSHIP_FUZZ_STRIDE, VALUE_FUZZ_SEEDS,
                   VALUE_FUZZ_STRIDE, batch, kova_check, matrix, soundness_coverage, ownership_fuzz, pack_cases, routing,
                   soundness_checks, summary_lines, target_cases, value_fuzz)
import verdicts


PROBE_PASS = 'native-probes: 200 passed, 0 failed, 0 skipped'
EPOLL_PASSES = list(verdicts.EPOLL_PASSES.elements())


def sequential(g, jobs, needs, stops):
    """batch.dispatch one job at a time, in the first order that keeps `needs`."""
    done = set()
    while len(done) < len(jobs):
        lane = next(lane for lane in jobs if lane not in done and needs[lane] <= done)
        done.add(lane)
        if not jobs[lane]() and lane in stops:
            raise ValueError(stops[lane])


class Verdicts(unittest.TestCase):
    def test_core_requires_both_roles_and_every_section_once(self):
        import core_casebook
        from core_check import SECTIONS

        with TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            native, llvm, log = (root / name for name in ('native', 'llvm', 'log'))
            native.write_text('native')
            llvm.write_text('reference')
            roles = (f'core compilers: native={verdicts.compiler_digest(native)} llvm={verdicts.compiler_digest(llvm)} '
                     f'clang=/bin/clang assets={root / "kova-runtime"}')
            sections = [f'core: {name} pass in 1.0s' for name in SECTIONS]
            summary = f'core: {len(SECTIONS)}/{len(SECTIONS)} sections passed'
            receipts = core_casebook.receipts()
            self.assertIn(core_casebook.ITERATION_RECEIPT, receipts)
            self.assertIn(core_casebook.WORKLOADS_RECEIPT, receipts)
            self.assertIn(core_casebook.COLLECTIONS_RECEIPT, receipts)
            log.write_text('\n'.join([roles, *sections, *receipts, summary]))
            lines = summary_lines(log)
            self.assertEqual(verdicts.core(lines, native, llvm, '/bin/clang'), [])
            for bad in ([], lines[1:], lines[:-1], [roles, *sections[1:], *receipts, summary], [*lines, sections[0]],
                        [roles, *sections, summary], [*lines, receipts[0]], [*lines[:-2], summary],
                        [*lines[:-2], receipts[-1] + ' stale', summary]):
                self.assertTrue(verdicts.core(bad, native, llvm, '/bin/clang'))
            self.assertTrue(verdicts.core(lines, llvm, native, '/bin/clang'))
            self.assertTrue(verdicts.core(lines, native, llvm, '/other/clang'))

    def test_release_file_needs_each_declared_test_listed_and_passed_uncached(self):
        package = Path(self.enterContext(TemporaryDirectory()))
        focus = 'format.test.kova'
        target = package / focus
        target.write_text('test "a" {}\ntest "b" (io: std::Io) {}\n')
        listing = ['other.test.kova: a', f'{focus}: a', f'{focus}: b']
        a, b = [f'pass  {focus} "{name}"' for name in 'ab']
        summary = f'2 of 2 tests ({target}): 2 passed'

        def check(rows, lines):
            return (verdicts.unit_selection(package, rows, [focus]) or verdicts.package_results(
                verdicts.file_listing(rows, focus), lines, selector=target))

        self.assertEqual(check(listing, [a, b, summary]), [])
        # Discovery and execution can agree on the same omission or wrong name.
        self.assertTrue(check(listing[:2], [a, f'1 of 1 tests ({target}): 1 passed']))
        renamed = [a, f'pass  {focus} "c"', summary]
        self.assertTrue(check(listing[:2] + [f'{focus}: c'], renamed))
        self.assertTrue(check(listing, renamed))
        for rows in ([], listing[:2], listing + listing[1:]):
            self.assertTrue(check(rows, [a, b, summary]))
        for lines in ([], [a, b], [a, a, summary], [a, summary], [a, b, b, summary],
                      [a, b.replace('pass', 'cached'), summary], [a, b, summary.replace('2 of 2', '2 of 3')],
                      [a, b, summary, '0 tests: 0 passed, 0 failed'], [a, b.replace(focus, 'other.test.kova'), summary]):
            self.assertTrue(check(listing, lines))

    def test_unit_selection_requires_each_file_and_each_declaration_once(self):
        source = Path(self.enterContext(TemporaryDirectory()))
        files = ['a.test.kova', 'b.test.kova']
        for name in files:
            (source / name).write_text('test "same title" {}')
        rows = [f'{name}: same title' for name in files]
        self.assertEqual(verdicts.unit_selection(source, rows, files), [])
        for selection in ([], files * 2, files + ['missing.test.kova']):
            self.assertTrue(verdicts.unit_selection(source, rows, selection))
        for listing in (rows[:1], rows[1:], rows * 2):
            self.assertTrue(verdicts.unit_selection(source, listing, files))
        target = source / files[1]
        target.write_text('')
        self.assertTrue(verdicts.unit_selection(source, rows[:1], files))
        target.write_text('test "same title" {}\ntest "" {}')
        self.assertTrue(verdicts.unit_selection(source, rows, files))
        target.write_text('test "same title" {}\n' * 2)
        self.assertTrue(verdicts.unit_selection(source, rows + rows[1:], files))

    def test_pack_diff_requires_both_forms_and_each_passing_cases_three_commands(self):
        rows = {'hello': {'status': 'pass'}, 'other': {'status': 'not-run'}}
        build = 'std pack matched: hello build hosted=0 written=12'
        run = 'std pack matched: hello run hosted=12 written=0'
        test = 'std pack matched: hello test hosted=27 written=0'
        summary = []
        self.assertEqual(verdicts.pack_diff([build, run, test], rows, summary), [])
        self.assertEqual(summary, ['std pack diff: 3 commands, 39 hosted and 12 written fragments matched'])
        for bad in ([], [build, run], [build, run, test, run], [build.replace('12', '0'), run, test]):
            self.assertTrue(verdicts.pack_diff(bad, rows, []))

    def test_prefix_diff_requires_every_pair_and_real_use_in_each_configuration(self):
        rows = {'hello': {'status': 'pass'}, 'other': {'status': 'not-run'}}
        lines = [f'std prefix matched: hello build {cache} used=1 packed=12 fragments=15 tests=0 warm={int(i >= 2)}'
                 for i, cache in enumerate(('off', 'populate', 'verify', 'reuse'))]
        self.assertEqual(verdicts.prefix_diff(lines, rows, [], 'build', True), [])
        self.assertTrue(verdicts.prefix_diff(lines, rows, [], 'build', False))
        for bad in [[], lines[:-1], lines * 2, [*lines, lines[0].replace('hello', 'other')],
                    [*lines[:-1], lines[-1].replace('used=1', 'used=0')],
                    [*lines[:-1], lines[-1].replace('packed=12', 'packed=0')],
                    [*lines[:-1], lines[-1].replace('warm=1', 'warm=0')]]:
            self.assertTrue(verdicts.prefix_diff(bad, rows, [], 'build', True))
        release = [f'std prefix matched: hello {cmd} off used=1 packed=0 fragments={frags} tests={tests} warm=0'
                   for cmd, frags, tests in [('check', 0, 0), ('build', 15, 0), ('test', 38, 4)]]
        self.assertEqual(verdicts.prefix_diff(release, rows, [], 'release', False), [])
        self.assertEqual(verdicts.prefix_diff(release[-1:], rows, [], 'test-off', False), [])
        self.assertTrue(verdicts.prefix_diff(release[-1:], rows, [], 'test-verify', False))
        for bad in (release[:-1], [line.replace('fragments=15', 'fragments=0') for line in release],
                    [line.replace('tests=4', 'tests=0') for line in release]):
            self.assertTrue(verdicts.prefix_diff(bad, rows, [], 'release', False))

    def test_qualification_requires_all_individual_check_verdicts(self):
        with TemporaryDirectory() as tmp:
            report = Path(tmp) / 'commands.tsv'
            header = 'sidecars\tcase\tcommand\tfixture\toccurrence\tverdict\tstream\tdetail\tstreams_equal\n'
            keys = [('a/b', 'check', 'format check', i) for i in (1, 2)]
            first = 'absent\ta/b\tcheck\tformat check\t1\tequal\t\t\tTrue\n'
            second = 'absent\ta/b\tcheck\tformat check\t2\tunported\trows\tmissing\tTrue\n'
            self.assertTrue(verdicts.qualified_checks(report, keys))
            report.write_text(header + first + second)
            self.assertEqual(verdicts.qualified_checks(report, keys), [])
            report.write_text(header + second + first)
            self.assertTrue(verdicts.qualified_checks(report, keys))
            report.write_text(header + first + second + second.replace('a/b', 'a/c'))
            self.assertTrue(verdicts.qualified_checks(report, keys))
            for bad in ('', first, second.replace('rows', 'bytes'), second.replace('True', 'False')):
                report.write_text(header + first + bad)
                self.assertTrue(verdicts.qualified_checks(report, keys))

    def test_missing_duplicate_and_red_summary(self):
        self.assertIsNotNone(verdicts.build(['install success']))
        self.assertIsNotNone(verdicts.build(['Build Summary: 4/4 steps succeeded'], units=True))
        self.assertIsNotNone(verdicts.build(['Build Summary: 3/4 steps succeeded']))
        green = 'Build Summary: 4/4 steps succeeded; 12/12 tests passed'
        self.assertIsNone(verdicts.build([green], units=True))
        self.assertIsNotNone(verdicts.build([green, 'Build Summary: partial'], units=True))

    def test_units_pass_with_skips_counted_and_fail_otherwise(self):
        build = lambda tail: verdicts.build([f'Build Summary: 4/4 steps succeeded; {tail}'], units=True)  # noqa: E731
        self.assertIsNone(build('11/12 tests passed (1 skipped)'))
        for red in ('10/12 tests passed (1 skipped)', '11/12 tests passed (1 failed)', '11/12 tests passed',
                    '10/12 tests passed (1 skipped, 1 failed)', '11/12 tests passed (1 crashed)', '0/1 tests passed (1 skipped)'):
            self.assertIsNotNone(build(red), red)

    def test_cases_counts_and_skips(self):
        self.assertFalse(verdicts.cases(['checked-heap cases: 3 cases, 0 failed'], 'checked-heap', 3))
        self.assertTrue(verdicts.cases(['checked-heap cases: 2 cases, 0 failed'], 'checked-heap', 3))
        self.assertTrue(verdicts.cases(['cases: 3 cases, 0 failed', 'cases: 3 cases, 1 failed'], None, 3))
        self.assertTrue(verdicts.cases(['cases: 3 cases, 0 failed', 'skip foo: missing cc'], None, 3))

    def test_cases_skipped_by_their_targets_mark_are_green_and_counted(self):
        total = 'cases: 3 cases, 0 failed'
        mark = 'skip mac: the build is for `linux-x86_64`, not `macos-arm64`, which its `needs.txt` names; expected.txt kept'
        absent = 'skip zlib: the C compiler finds no `zlib.h`, which its `needs.txt` names; expected.txt kept'
        count = lambda n: f'cases: {n} case(s) skipped for missing prerequisites, named above'  # noqa: E731
        self.assertFalse(verdicts.cases([total, mark, count(1)], None, 3))
        self.assertFalse(verdicts.cases([total, mark, mark.replace('mac', 'mac2'), count(2)], None, 3))
        for lines in ([total, absent, count(1)], [total, mark, absent, count(2)], [total, mark],
                      [total, mark, count(2)], [total, count(1)], [total, mark, count(1), count(1)]):
            with self.subTest(lines=lines):
                self.assertTrue(verdicts.cases(lines, None, 3))

    def test_written_static_requires_one_total_and_one_outcome_verdict(self):
        total = 'written-static cases: 48 cases, 0 failed'
        outcomes = 'written-static cases: 7 passed, 0 declined, 0 failed, 41 not run'
        actions = 'written-static actions: 9 passed, 0 declined, 0 failed, 3 not run; 4 musl, 5 glibc-linked'
        self.assertEqual(verdicts.cases([total, outcomes, actions], 'written-static', 48), [])
        for lines in ([total, actions], [outcomes, actions], [total, outcomes],
                      [total, total, actions], [total, outcomes, outcomes, actions],
                      [total, outcomes, 'written-static cases: partial', actions],
                      [total, outcomes.replace('41 not run', '40 not run'), actions]):
            with self.subTest(lines=lines):
                self.assertTrue(verdicts.cases(lines, 'written-static', 48))

    def test_probes_timing_line_is_not_a_second_verdict(self):
        costs = 'native-probes: 1.00 s wall, 1.23 s CPU; timings: zig-out/native-probes.tsv'
        self.assertIsNone(verdicts.probes([*EPOLL_PASSES, costs, PROBE_PASS]))
        self.assertIsNotNone(verdicts.probes([*EPOLL_PASSES, costs]))
        self.assertIsNotNone(verdicts.probes([*EPOLL_PASSES, costs, PROBE_PASS, PROBE_PASS]))
        for red in ('199 passed, 1 failed, 0 skipped', '199 passed, 0 failed, 1 skipped'):
            self.assertIsNotNone(verdicts.probes([*EPOLL_PASSES, costs, f'native-probes: {red}']))

    def test_probes_require_each_epoll_receipt_exactly_once(self):
        self.assertEqual(len(set(EPOLL_PASSES)), 26)
        self.assertIsNone(verdicts.probes([*reversed(EPOLL_PASSES), PROBE_PASS]))
        first, second, *rest = EPOLL_PASSES
        for lines in ([], [second, *rest], [second, second, *rest], [*EPOLL_PASSES, first],
                      [first.replace(': pass', ': fail'), second, *rest],
                      [*EPOLL_PASSES, 'epoll: lookup release 4 workers plain: pass']):
            with self.subTest(count=len(lines), first=lines[:1]):
                self.assertIsNotNone(verdicts.probes([*lines, PROBE_PASS]))

    def test_probe_timings_and_partial_epoll_receipts_follow_the_exact_selection(self):
        timings = Path(self.enterContext(TemporaryDirectory())) / 'times.tsv'
        names = ['epoll-lookup-release-threaded', 'main-parameters']
        lines = ['epoll: lookup release default workers threaded: pass',
                 f'native-probes: 1.00 s wall, 1.23 s CPU; timings: {timings}',
                 'native-probes: 2 passed, 0 failed, 0 skipped']
        header = 'probe\tstatus\twall_s\tcpu_s\n'
        rows = [f'{name}\tpassed\t1.000\t0.500\n' for name in names]
        self.assertTrue(verdicts.probe_receipts(lines, timings, names))
        timings.write_text(header + ''.join(rows))
        self.assertFalse(verdicts.probe_receipts(lines, timings, names))
        for bad in (lines[1:], lines + lines[:1], lines[::2], lines[:-1] + [PROBE_PASS]):
            self.assertTrue(verdicts.probe_receipts(bad, timings, names))
        for bad in (rows[:1], rows[:1] * 2, rows[::-1], [rows[0], rows[1].replace('passed', 'skipped')]):
            timings.write_text(header + ''.join(bad))
            self.assertTrue(verdicts.probe_receipts(lines, timings, names))

    def test_unittest(self):
        self.assertIsNone(verdicts.unittest(['Ran 56 tests in 0.4s', 'OK']))
        self.assertIsNone(verdicts.unittest(['Ran 3 tests in 0.1s', 'OK (skipped=1)']))
        for lines in (['Ran 0 tests in 0.0s', 'OK'], ['Ran 3 tests in 0.1s', 'FAILED (failures=1)'], ['OK']):
            self.assertIsNotNone(verdicts.unittest(lines), lines)
        self.assertTrue(all(verdicts.SUMMARY.match(line) for line in ('Ran 3 tests in 0.1s', 'OK', 'FAILED (errors=1)')))

    def test_a_folders_modules_run_side_by_side_as_one_unittest_run(self):
        def run(folder):
            ran = subprocess.run(UNITTESTS, cwd=folder, capture_output=True, text=True)
            return ran.returncode, ran.stderr, verdicts.unittest(ran.stderr.splitlines())
        with TemporaryDirectory(prefix='kova-gate-test.', dir='/var/tmp') as tmp:
            folder = Path(tmp)
            (folder / 'test_a.py').write_text(
                'import unittest\nclass A(unittest.TestCase):\n    def test_a(self): pass\n'
                '    @unittest.skip("no")\n    def test_skipped(self): pass\n')
            (folder / 'test_b.py').write_text(
                'import unittest\nclass B(unittest.TestCase):\n    def test_b(self): pass\n')
            status, output, verdict = run(folder)
            self.assertEqual((status, verdict), (0, None), output)
            self.assertIn('Ran 3 tests in ', output)
            self.assertTrue(output.endswith('\nOK (skipped=1)\n'), output)
            (folder / 'test_c.py').write_text(
                'import unittest\nclass C(unittest.TestCase):\n    def test_c(self): self.assertEqual(1, 2)\n')
            (folder / 'test_d.py').write_text('raise RuntimeError("broken at import")\n')
            status, output, verdict = run(folder)
            self.assertEqual(status, 1)
            self.assertIsNotNone(verdict)
            self.assertIn('AssertionError: 1 != 2', output)
            self.assertIn('RuntimeError: broken at import', output)
            self.assertTrue(output.endswith('\nFAILED (failures=1, errors=1, skipped=1)\n'), output)
            self.assertIn('Ran 5 tests in ', output)
            # A test that ends its worker process: an error, not a module that vanishes.
            (folder / 'test_e.py').write_text(
                'import os, unittest\nclass E(unittest.TestCase):\n    def test_e(self): os._exit(0)\n')
            status, output, verdict = run(folder)
            self.assertEqual(status, 1)
            self.assertIsNotNone(verdict)
            self.assertIn('ERROR: test_e.py: no result, a worker process died', output)

    def test_acceptance(self):
        with TemporaryDirectory() as tmp:
            log, compiler = Path(tmp) / 'run.log', Path(tmp) / 'kova'
            compiler.write_bytes(b'compiler')
            header = dict(kova_sha256=verdicts.compiler_digest(compiler), source_git_sha='head', tier='dev')
            rows = []
            for case in ('hello', 'main_plain', 'math_crypto', 'wordfreq', 'shutdown', 'process_self', 'self_file'):
                for action in (['run'] if case == 'self_file' else ['run', 'test', 'build']):
                    calls = [dict(argv=[str(compiler.resolve()), action, '--internal-verify-lowered'], trace=['entry'], status=0)]
                    if action == 'build':
                        calls.append(dict(trace=['product'], status=0))
                    if case == 'main_plain' and action != 'test':
                        calls[-1]['status'] = 42
                    if case == 'shutdown' and action != 'test':
                        calls[-1]['trace'].append('2 --- SIGINT {si_signo=SIGINT} ---')
                    if case == 'process_self' and action == 'test':
                        action = 'test:executable'
                        calls[0]['argv'].append('--name=executable')
                    calls[0]['argv'].append(str(Path(tmp) / case))
                    rows.append(dict(case=case, action=action, verdict='pass', no_c_tools=True, elf=True, invocations=calls))
            result = {'summary': {'pass': 19, 'pending': 0, 'fail': 0}}

            def errors():
                log.write_text(''.join(json.dumps(row) + '\n' for row in [header, *rows, result]))
                return verdicts.acceptance(log, compiler, 'head', 'dev', True, summary_lines(log))

            self.assertEqual(errors(), [])
            for obj, key, bad in [(header, 'kova_sha256', 'other'), (header, 'tier', 'release'),
                                  (result['summary'], 'pending', 1), (result['summary'], 'fail', 1),
                                  (rows[0], 'case', 'self_file'), (rows[0], 'verdict', 'pending'),
                                  (rows[2], 'invocations', rows[2]['invocations'][:1]),
                                  (rows[0]['invocations'][0], 'trace', []),
                                  (rows[3]['invocations'][0], 'status', 0),
                                  (rows[12]['invocations'][0], 'trace', ['entry']),
                                  (rows[14]['invocations'][1], 'trace', ['product']),
                                  (rows[0]['invocations'][0], 'argv', rows[6]['invocations'][0]['argv']),
                                  (rows[0]['invocations'][0], 'argv', [str(compiler), 'run', 'hello'])]:
                with self.subTest(key=key):
                    old, obj[key] = obj[key], bad
                    self.assertTrue(errors())
                    obj[key] = old
            rows.pop()
            self.assertTrue(errors())


class Registrations(unittest.TestCase):
    def test_every_check_names_its_verdict(self):
        """`validate` is required, but Python only says so when a tier calls the lane: the main tier crashed."""
        tree = ast.parse((Path(__file__).parent / 'batch.py').read_text())
        is_check = lambda node: isinstance(node, ast.Attribute) and node.attr == 'check' and ast.unparse(node.value) == 'g'
        calls = [node for node in ast.walk(tree) if isinstance(node, ast.Call)
                 and (is_check(node.func) or ast.unparse(node.func) == 'partial' and node.args and is_check(node.args[0]))]
        self.assertGreater(len(calls), 10)
        for call in calls:
            self.assertIn('validate', [k.arg for k in call.keywords], f'batch.py:{call.lineno}')


class Receipts(unittest.TestCase):
    def setUp(self):
        tmp = TemporaryDirectory(prefix='kova-gate-test.', dir='/var/tmp')
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        scope = self.root / 'scope'  # the delegated scope a command runs in, passed through
        scope.write_text('#!/bin/sh\nexec "$@"\n')
        scope.chmod(0o755)
        self.enterContext(patch.object(target_cases(), 'DELEGATED', [str(scope)]))
        self.out = self.enterContext(redirect_stdout(io.StringIO()))
        # A Gate's slots come from the machine (a command per CPU); the side-by-side fuzz chunks need three at once.
        self.enterContext(patch('batch.host_slots', return_value=(4, 2)))

    def driver(self, verbose=False):
        g = Gate(self.root, {'ownership_fuzz': False, 'tls_suites': False},
                 'commit', verbose=verbose)
        g.tools = {'zig': Path('/usr/bin/zig')}
        return g

    def run_batch(self, g, support, checks):
        with (patch('batch.git', side_effect=[f'100644 {"a" * 40} 0\tsrc/main.zig\0', 'tests/cases/programs/hello/expected.txt\0', '']),
              patch('batch.Support.at', return_value=support),
              patch('batch.dispatch', side_effect=sequential),
              patch('batch.python_tests', return_value=True), patch('batch.kova_check', return_value=True),
              patch('batch.pack_cases', return_value=True),
              patch('batch.case_classes', return_value={'hello': {'class': 'eligible'}}) as classes,
              patch('batch.CaseLanes') as cases,
              patch.object(g, 'check', side_effect=checks) as check,
              patch('batch.route_checks'), patch('batch.soundness_checks') as soundness):
            cases.return_value.run.return_value = {'cases': {'hello': {'class': 'eligible'}}, 'cases-diagnostics': {}}
            batch(g)
        return check, classes, soundness

    def test_native_tls_requires_each_script_target_and_compiler_action(self):
        only = 'tls-suites'
        g = Gate(self.root, dict(development_roles('full', only), tier='full', full=True, base='base',
                                lanes={only: ['full']}, only=only, tls_suites=True), 'commit')
        tools = ROOT / 'tools/tls_suites'
        with (patch.object(target_cases(), 'host_target', return_value='linux-x86_64'),
              patch('batch.Support.at', return_value=Support(False, False)), patch('batch.dispatch', sequential),
              patch.object(g, 'check', return_value=True) as check):
            batch(g)
        jobs = {call.args[0]: call for call in check.call_args_list}
        scripts = {'wycheproof', 'x509', 'limbo', 'openssl', 'bogo'}
        targets = {'parse', 'pem', 'verify', 'client'}
        self.assertEqual(set(jobs), {f'tls-{s}' for s in scripts} | {f'tls-fuzz-{t}' for t in targets})
        flag = '--internal-verify-lowered'
        for lane, call in jobs.items():
            name = lane.removeprefix('tls-')
            script = 'x509_diff' if name == 'x509' else name.split('-')[0]
            args = [f'--targets={name[5:]}'] if script == 'fuzz' else []
            self.assertEqual(call.args[1], ['bash', tools / f'{script}.sh', g.candidate, flag, *args])
            self.assertTrue(call.kwargs['suite_cap'])

        # Run the shell adapter offline. The compiler sees the same arguments as the log,
        # including when the harness captures test output separately.
        g.candidate.parent.mkdir(parents=True)
        g.candidate.write_text('#!/bin/sh\necho "$*" >> "$0.args"\n')
        g.candidate.chmod(0o755)
        script = ('set -eu; . "$0"; kova build --out-dir=. --release --sanitize package; '
                  'kova test --release package >/dev/null 2>&1')
        cmd = ['bash', '-c', script, tools / 'compiler.sh']
        for invalid in ([], ['kova'], [self.root / 'missing']):
            self.assertEqual(subprocess.run([*cmd, *invalid], capture_output=True).returncode, 2)
        log = self.root / 'compiler.log'
        with log.open('w') as stderr:
            subprocess.run([*cmd, g.candidate, flag], stderr=stderr, check=True)
        build, test = summary_lines(log)
        actual = g.candidate.with_suffix('.args').read_text().splitlines()
        self.assertEqual([build, test], [f'tls compiler: {g.candidate} {args}' for args in actual])
        judge = jobs['tls-fuzz-client'].kwargs['validate']
        result = 'fuzz: client: 100 cases from seed 42, passed, 12 CPU-s'
        self.assertFalse(any(judge([build, test, result])))
        for bad in ([build, result], [build, test], [build, test, result.replace('client', 'parse')],
                    [build.replace(flag, ''), test, result], [build.replace('--sanitize', ''), test, result]):
            self.assertTrue(any(judge(bad)))

        # A stale exception makes the real producer fail even with the same valid totals.
        lines, outcomes, go, expected = (self.root / n for n in ('lines', 'outcomes', 'go', 'expected'))
        lines.write_text('sample SUCCESS 0 example.org 0 cert\n')
        outcomes.write_text('sample SUCCESS\n')
        go.write_text('{"results":[{"id":"sample","actual_result":"SUCCESS"}]}')
        call = jobs['tls-limbo']
        for extra in ('', 'sample # stale exception\n'):
            expected.write_text(extra)
            ran = subprocess.run([sys.executable, tools / 'limbo.py', 'report', lines, outcomes, go, outcomes, expected],
                                 capture_output=True, text=True)
            summary = [build.replace(' --sanitize', ''), *ran.stdout.splitlines()]
            self.assertFalse(any(call.kwargs['validate'](summary)))
            step = Step('tls-limbo', 'run', ran.returncode, 1, 1, summary)
            with patch.object(g, 'run', return_value=step):
                self.assertEqual(g.check(*call.args, **call.kwargs), not extra)

    def test_single_difftest_requires_all_recorded_results(self):
        for tier in ('main', 'full'):
            with self.subTest(tier=tier):
                self.check_difftest(tier)

    def check_difftest(self, tier):
        g = self.driver()
        g.config.update(tier=tier, base='base', lanes={}, only='difftest', **development_roles(tier, 'difftest'))
        g.tools = {}
        with (patch.object(target_cases(), 'host_target', return_value='linux-x86_64'),
              patch('batch.Support.at', return_value=Support(False, False)), patch('batch.dispatch', sequential),
              patch.object(g, 'check', return_value=True) as check):
            batch(g)
        call, = check.call_args_list
        lane, argv = call.args
        self.assertEqual(lane, 'difftest')
        self.assertEqual(argv[1:4], [ROOT / 'tools/difftest.py', g.tmp / 'candidate/bin/kova', '--seeds=0..127'])
        self.assertEqual(argv[4:], [f'--output={g.artifacts / "difftest/failures"}']
                         + (['--verify-lowered'] if tier == 'full' else []))
        judge = call.kwargs['validate']
        good = 'difftest: 128 seeds (0..127), fast native = optimised native = recorded results; 0 mismatches'
        if tier == 'full':
            self.assertTrue(any(judge([good])))
            good += '; lowered verification'
        self.assertTrue(any(judge([good, good.replace('0..127', '1..128')])))
        self.assertEqual(judge([good]), [None])
        self.assertTrue(any(judge([good.replace('0 mismatches', '1 mismatch')])))
        self.assertTrue(any(judge([good.replace('128 seeds', '127 seeds')])))

    def test_check_sweep_requires_complete_actions_and_an_exact_total(self):
        g = self.driver()
        self.enterContext(patch.object(target_cases(), 'host_target', return_value='linux-x86_64'))
        self.enterContext(patch('batch.sys.platform', 'linux'))
        paths = {name: self.root / name for name in ('plain', 'internal')}
        for path in paths.values():
            path.mkdir()
        (paths['internal'] / 'internals.txt').touch()
        cost = dict(cpu_us=1, wall_us=2)
        summary = 'check cases: 2 cases, 0 failed'

        def run(lane, label, argv, **kwargs):
            self.assertEqual(argv[:3], [sys.executable, '-B', PYTHON_RUNNER])
            if label == 'containment':
                self.assertEqual(argv[3:], ['--check-cgroups'])
                return Step(lane, label, 0, 1, 1, ['cases: cgroup v2 containment ready'])
            report, = kwargs['evidence']
            self.assertEqual(argv[3:], [g.tmp / 'debug/bin/kova', g.root / 'tests/cases', '--jobs=3',
                                        f'--report={report}', '--mode=check'])
            self.assertEqual((kwargs['kind'], kwargs['suite_cap']), ('cases', True))
            report.parent.mkdir(exist_ok=True)
            rows = [{'case': 'plain', 'class': 'eligible', 'status': 'pass', 'timing': cost | {'actions': actions}},
                    {'case': 'internal', 'class': 'eligible', 'status': 'not-run', 'timing': cost | {'actions': []}}]
            report.write_text(''.join(json.dumps(row) + '\n' for row in rows))
            return Step(lane, label, rc, 1, 1, [total])

        check = [{'kind': 'check', 'cost': cost}]
        with patch.object(g, 'run', side_effect=run):
            for actions, total, rc, ok in [(check, summary, 0, True), ([], summary, 0, False),
                                           (check, summary.replace('2 cases', '1 cases'), 0, False),
                                           (check, summary, 1, False)]:
                self.assertEqual(kova_check(g, g.tmp / 'debug', paths), ok)

    def test_bad_store_stops_before_the_sweep(self):
        g = self.driver()
        for lane in ('check-cache', 'fragment-cache'):
            good = lane.replace('-', ' ') + ': linked'
            for rc, lines in [(1, [good]), (0, []), (0, [good, good])]:
                with patch.object(g, 'run', return_value=Step(lane, 'store', rc, 1, 1, lines)) as run:
                    self.assertFalse(kova_check(g, g.prefix, {}, lane))
                    self.assertEqual(run.call_count, 1)
                    self.assertEqual(run.call_args.args[1], 'store')

    def test_prefix_passes_run_with_and_without_the_packs_only_where_applicable(self):
        g = self.driver()
        lane = 'std-prefix-diff'
        folder = g.artifacts / lane
        folder.mkdir()

        def run(lane, label, argv, *, env, evidence, **kw):
            self.assertIn('--mode=check', argv)
            report, = evidence
            report.write_text(json.dumps({'case': 'hello', 'class': 'eligible', 'status': 'pass'}) + '\n')
            (folder / f'{label}.log').touch()
            return Step(lane, label, 0, 1, 1, ['check cases: 1 case, 0 failed'])

        with patch.object(g, 'run', side_effect=run) as invoke, patch('verdicts.prefix_diff', return_value=[]):
            self.assertTrue(pack_cases(g, g.prefix, {'hello'}, lane))
        passes = [(c.kwargs['env']['KOVA_INTERNAL_STD_PREFIX_DIFF'], 'KOVA_INTERNAL_NO_STD_PACK' not in c.kwargs['env'])
                  for c in invoke.call_args_list]
        self.assertEqual(passes, [('release', False), ('check', False), ('build', False), ('build', True),
                                  *((mode, packed) for packed in (False, True)
                                    for mode in ('test-off', 'test-populate', 'test-verify', 'test-reuse'))])

    def test_pack_execution_rejects_source_fallback_even_if_hello_passes(self):
        for hosted, written in [(0, 12), (27, 0)]:
            g = self.driver()
            steps = [Step('std-pack', cmd, 0, 1, 1, [f'std pack: {form} linked={hits}/38 std operator graphs=0'])
                     for cmd, form, hits in [('test', 'hosted', hosted), ('build', 'written', written)]]
            with patch.object(g, 'run', side_effect=steps):
                self.assertFalse(pack_cases(g, g.prefix, {'hello'}, 'std-pack'))
            self.assertIn('expected one verdict', g.verdicts['std-pack'][1][0])

    def pack_driver(self):
        g = self.driver()
        g.config.update(tier='full', **development_roles('full', 'std-pack'))
        g.candidate = g.tmp / 'candidate/bin/kova'
        (g.artifacts / 'std-pack').mkdir()
        return g

    def test_candidate_pack_requires_both_forms_and_the_ordered_case_actions(self):
        case = self.root / 'example'
        case.mkdir()
        (case / 'expected.txt').write_text('exit: 0\n')
        hosted = 'std pack: hosted linked=2/3 std operator graphs=1'
        written = 'std pack: written linked=1/4 std operator graphs=0'
        for fault in ('verify', 'wrong-form', 'extra', 'missing-graphs', 'impossible', 'missing', 'reordered', None):
            g = self.pack_driver()
            def run(lane, label, argv, **kw):
                lines = []
                if label == 'verify':
                    self.assertEqual(argv, [g.candidate, '--internal-verify-std-packs', g.candidate.with_name('kova-runtime')])
                elif label in ('test', 'build'):
                    self.assertEqual(argv, [g.candidate, label, '--no-cache', '.'])
                    self.assertEqual(kw['env'], dict(KOVA_TEST_FRESH='1', KOVA_INTERNAL_STD_PACK_STATS='1'))
                    lines = [hosted] if label == 'test' else {
                        'wrong-form': [hosted], 'extra': [written, hosted], 'missing-graphs': [written.split(' std')[0]],
                        'impossible': [written.replace('1/4', '5/4')]}.get(fault, [written])
                else:
                    self.assertEqual(argv[:4], [sys.executable, '-B', PYTHON_RUNNER, g.candidate])
                    self.assertIn('--mode=ordinary', argv)
                    cost = dict(cpu_us=1, wall_us=1)
                    actions = [dict(kind=k, cost=cost) for k in ('test_default', 'format')]
                    if fault == 'missing':
                        actions.pop()
                    if fault == 'reordered':
                        actions.reverse()
                    row = {'case': 'example', 'class': 'eligible', 'status': 'pass', 'timing': dict(cost, actions=actions)}
                    kw['evidence'][0].write_text(json.dumps(row) + '\n')
                    lines = ['cases: 1 case, 0 failed']
                return Step(lane, label, int(label == fault), 1, 1, lines)

            with self.subTest(fault=fault), patch.object(g, 'run', side_effect=run) as invoke:
                self.assertEqual(pack_cases(g, g.prefix, {'example': case}, 'std-pack'), fault is None, g.verdicts)
                self.assertEqual(invoke.call_count, 1 if fault == 'verify' else 4 if fault in ('missing', 'reordered', None) else 3)

    def test_arm_pack_pass_preserves_written_target_and_ratchet(self):
        from batch import std_case_pass
        ratchet = self.root / 'tests/targets/linux-arm64.txt'
        ratchet.parent.mkdir(parents=True)
        ratchet.write_text('example\n')
        for rc, status in [(0, 'pass'), (1, 'pass'), (125, 'pass'), (2, 'pass'), (0, 'fail')]:
            g = self.pack_driver()
            g.root = self.root
            report = g.artifacts / 'std-pack/cases.jsonl'
            report.write_text(json.dumps({'case': 'example', 'class': 'eligible', 'status': status}) + '\n')
            step = Step('std-pack', 'run', rc, 1, 1, [])
            paths = {'example': self.root}
            with (self.subTest(rc=rc, status=status), patch.object(target_cases(), 'host_target', return_value='linux-arm64'),
                  patch.object(g, 'run', return_value=step) as invoke, patch('check_cases.validate', return_value=[]) as validate):
                errors = std_case_pass(g, g.prefix, paths, 'std-pack', 'run')
                self.assertEqual(bool(errors), status == 'fail' or rc == 2)
                self.assertEqual(invoke.call_args.args[2][5:7], ['--mode=written-static', '--target=linux-arm64'])
                validate.assert_called_once_with(report, paths, step.summary, 'written-static', 'linux-arm64')

    def test_mac_pack_pass_gives_the_zig_runner_only_flags_it_knows(self):
        from batch import CASE_JOBS, std_case_pass
        ratchet = self.root / 'tests/targets/macos-arm64.txt'
        ratchet.parent.mkdir(parents=True)
        ratchet.write_text('example\n')
        g = self.pack_driver()
        g.root, g.config = self.root, {}
        report = g.artifacts / 'std-pack/cases.jsonl'
        report.write_text(json.dumps({'case': 'example', 'class': 'eligible', 'status': 'pass'}) + '\n')
        with (patch.object(target_cases(), 'host_target', return_value='macos-arm64'),
              patch.object(g, 'run', return_value=Step('std-pack', 'run', 0, 1, 1, [])) as invoke):
            self.assertFalse(std_case_pass(g, g.prefix, {'example': self.root}, 'std-pack', 'run'))
        self.assertEqual(invoke.call_args.args[2], [g.prefix / 'bin/cases', g.prefix / 'bin/kova', self.root / 'tests/cases',
                                                    f'--jobs={CASE_JOBS}', f'--report={report}'])

    def test_pack_diff_rejects_unexplained_not_run_even_with_real_hits(self):
        g = self.driver()
        g.root = self.root
        lane = 'std-pack-diff'
        folder = g.artifacts / lane
        folder.mkdir()
        (folder / 'run.log').write_text(''.join(
            f'std pack matched: hello {cmd} hosted={hosted} written={written}\n'
            for cmd, hosted, written in [('build', 0, 12), ('run', 12, 0), ('test', 27, 0)]))
        (folder / 'cases.jsonl').write_text(''.join(
            json.dumps({'case': name, 'class': 'eligible', 'status': status}) + '\n'
            for name, status in [('hello', 'pass'), ('other', 'not-run')]))
        with patch.object(g, 'run', return_value=Step(lane, 'run', 0, 1, 1, ['check cases: 2 cases, 0 failed'])):
            self.assertFalse(pack_cases(g, g.prefix, {'hello', 'other'}, lane))
            other = g.root / 'tests/cases/modules/other'
            other.mkdir(parents=True)
            (other / 'internals.txt').touch()
            self.assertTrue(pack_cases(g, g.prefix, {'hello', 'other'}, lane))

    def test_committed_zig_format_checks_regular_files_only(self):
        g = self.driver()
        g.config.update(base='base', only='zig-fmt', lanes={}, heap_filter=[])
        blob = 'a' * 40
        index = f'100644 {blob} 0\t copy.zig\0' f'120000 {blob} 0\tlink.zig\0' f'100755 {blob} 0\ttool.zig\0'
        with (patch('batch.git', return_value=index) as git,
              patch('batch.Support.at', return_value=Support(False, False)),
              patch.object(g, 'check', return_value=True) as check):
            batch(g)
        git.assert_called_once_with('ls-files', '--stage', '-z', '--', '*.zig', ':(exclude)vendor/**')
        self.assertEqual(check.call_args.args, ('zig-fmt', ['zig', 'fmt', '--check', './ copy.zig', './tool.zig']))

    def test_full_batch_uses_one_verified_install_and_one_unfiltered_probe_run(self):
        g = self.driver()
        g.config.update(base='base', full=True, lanes=routing().gate_lanes(None, full=True),
                        heap_filter=[], sanitized_filter=[], tls_suites=True)
        (g.prefix / 'bin').mkdir(parents=True)
        (g.prefix / 'bin/stale').touch()
        checks, classes, soundness = self.run_batch(g, Support(test_slow=False, probe_tier=False), lambda *a, **k: True)
        # The builds install side by side into one folder, emptied before any starts.
        self.assertFalse((g.prefix / 'bin/stale').exists())

        self.assertEqual(checks.call_args_list[0].args, ('zig-fmt', ['zig', 'fmt', '--check', './src/main.zig']))
        (install,) = [call for call in checks.call_args_list if call.args[0] == 'release-build']
        self.assertEqual(install.args, ('release-build', ['zig', 'build', 'install', 'cases-runner',
                         '--summary', 'all', '-p', g.prefix, '-Doptimize=ReleaseSafe',
                         '-Dverify-lowered=true']))
        self.assertIsNone(install.kwargs['prepare'])
        self.assertEqual(install.kwargs['kind'], 'build')
        self.assertIsNone(install.kwargs.get('suite_cap'))
        debug = g.tmp / 'debug'
        units = {'debug-units': ['zig', 'build', 'test-units', 'install', '--summary', 'all',
                                 '-p', debug, '-Doptimize=Debug'],
                 'std-pack-build': ['zig', 'build', 'install', 'cases-runner', '--summary', 'all',
                                    '-p', g.tmp / 'std-pack', '-Doptimize=ReleaseFast'],
                 'release-units': ['zig', 'build', 'test-units', '--summary', 'all', '-p', g.prefix,
                                   '-Doptimize=ReleaseSafe', '-Dverify-lowered=true']}
        kova = g.prefix / 'bin/kova'
        for call in checks.call_args_list:
            lane, argv = call.args
            if lane in units:
                self.assertEqual(argv, units.pop(lane))
                # An optimized compile of every unit test dominates release-units: a build's cap, not a suite's.
                self.assertEqual((call.kwargs['kind'], call.kwargs.get('suite_cap')), ('test' if lane == 'debug-units' else 'build', None))
            elif lane not in {'zig-fmt', 'release-build', 'case-containment', 'runtime-conformance'}:
                self.assertIn(kova, argv, lane)
        self.assertFalse(units)
        self.assertEqual(classes.call_args.args, (g, {'hello'}))
        self.assertEqual(soundness.call_args.args[1]('hand-probes'), kova)
        self.assertIn('hand-probes', soundness.call_args.args[3])

        (conformance,) = [call for call in checks.call_args_list if call.args[0] == 'runtime-conformance']
        self.assertEqual(conformance.args[1][:4], [sys.executable, '-B', ROOT / 'tools/runtime_conformance.py', 'host'])
        judge = conformance.kwargs['validate']
        passed = [f'runtime passed: {target} {suite}_test.c {mode}' for target in conformance.args[1][3:]
                  for suite in ('conformance', 'stress') for mode in ('dev', 'dev-threads', 'release', 'release-threads')]
        summary = f'runtime conformance: {len(passed)} passed, 0 built only, 0 failed, 0 not run'
        self.assertEqual(judge(passed + [summary]), [None])
        for rows in (passed[1:], passed[1:] + [passed[1]], [], passed + [summary]):
            self.assertTrue(any(judge(rows + [summary])))
        for red in ('8 passed, 0 built only, 0 failed, 8 not run', '8 passed, 8 built only, 0 failed, 0 not run',
                    '0 passed, 0 built only, 0 failed, 0 not run'):
            self.assertTrue(any(judge(passed + [f'runtime conformance: {red}'])), red)

        (parity,) = [call for call in checks.call_args_list if call.args[0] == 'c-table-parity']
        judge = parity.kwargs['validate']
        green = 'c-table-parity: linux-x86_64: 2 tables, 0 different; target check matched'
        self.assertEqual(judge([green]), [])
        for red in (green.replace('x86_64', 'arm64'), green.replace('2 tables', '1 tables'),
                    green.replace('0 different', '1 different'), green.replace('matched', 'failed')):
            self.assertTrue(judge([red]))
            self.assertTrue(judge([green, red]))
        self.assertTrue(judge(['linux-x86_64 c: 10 bytes, SHA256 00']))

        (probe,) = [call for call in checks.call_args_list if call.args[0] == 'native-probes']
        timings = g.artifacts / 'native-probes/probes.tsv'
        self.assertEqual(probe.args[1], [sys.executable, ROOT / 'tests/probes/run.py',
                                        kova, '--jobs=3', f'--timings={timings}'])
        self.assertEqual(probe.kwargs['env'], {'KOVA_PROBE_RELEASE': str(kova)})
        self.assertEqual(probe.kwargs['evidence'], (timings,))
        green = 'Build Summary: 1/1 steps succeeded'
        validate = probe.kwargs['validate']
        self.assertTrue(any(validate([green, PROBE_PASS, *EPOLL_PASSES])))  # no timings
        names = [p.name for p in target_cases().load_probe_runner().discover(ROOT / 'tests/probes', None)]
        timings.parent.mkdir(exist_ok=True)
        timings.write_text('probe\tstatus\twall_s\tcpu_s\n' + ''.join(f'{n}\tpassed\t1.000\t0.300\n' for n in names))
        self.assertFalse(any(validate([f'native-probes: 1.00 s wall, 1.23 s CPU; timings: {timings}',
                                       f'native-probes: {len(names)} passed, 0 failed, 0 skipped', *EPOLL_PASSES])))
        self.assertTrue(any(validate([green, PROBE_PASS])))

    def test_runtime_trigger_runs_the_fast_runtime_probes_and_slow_units_where_offered(self):
        g = self.driver()
        g.config.update(base='base', lanes={'runtime-probes': ['runtime']}, heap_filter=[], sanitized_filter=[])
        checks, _, _ = self.run_batch(g, Support(test_slow=True, probe_tier=True), lambda *a, **k: True)
        (probe,) = [call for call in checks.call_args_list if call.args[0] == 'native-probes']
        self.assertEqual(probe.args[1][-2:], ['--tier=fast', '--filter=' + ','.join(routing().RUNTIME_PROBES)])
        self.assertTrue(any(probe.kwargs['validate'](['Build Summary: 1/1 steps succeeded', PROBE_PASS])))
        (slow,) = [call for call in checks.call_args_list if call.args[0] == 'test-slow']
        self.assertEqual(slow.args[1][:3], ['zig', 'build', 'test-slow'])
        self.assertEqual(slow.kwargs['kind'], 'test')
        self.assertNotIn('release-units', [call.args[0] for call in checks.call_args_list])

    def test_batch_refuses_to_dispatch_without_cgroup_v2(self):
        g = self.driver()
        g.config.update(tier='main', base='base', lanes={}, heap_filter=[], sanitized_filter=[])
        with (patch('batch.git', side_effect=[f'100644 {"a" * 40} 0\tsrc/main.zig\0', 'tests/cases/programs/hello/expected.txt\0', '']),
              patch('batch.Support.at', return_value=Support(test_slow=False, probe_tier=False)),
              patch('batch.dispatch', side_effect=sequential),
              patch('batch.python_tests', return_value=True), patch('batch.kova_check', return_value=True),
              patch.object(g, 'check', side_effect=lambda lane, *a, **k: lane != 'case-containment') as checks,
              self.assertRaisesRegex(ValueError, 'delegated cgroup v2 containment required')):
            batch(g)
        self.assertEqual([call.args[0] for call in checks.call_args_list],
                         ['zig-fmt', 'debug-units', 'release-build', 'case-containment'])
        self.assertEqual(checks.call_args.args[1], [sys.executable, '-B', ROOT / 'tools/gate/check_cases.py', '--check-containment'])
        validate = checks.call_args.kwargs['validate']
        self.assertFalse(any(validate(['cases: watchdog controls passed'])))
        self.assertTrue(any(validate(['cases: cgroup v2 containment ready'])))
        self.assertTrue(any(validate(['cases: delegated cgroup v2 required'])))

    def test_exit_status_required_even_with_green_summary(self):
        g = self.driver()
        for rc in (1, 124, 137):
            self.assertFalse(g.check(f'exit-{rc}', ['sh', '-c', f'echo "Build Summary: 1/1 steps succeeded"; exit {rc}'],
                                     validate=lambda lines: [verdicts.build(lines)]))
        self.assertFalse(g.check('no-summary', ['true'], validate=lambda lines: [verdicts.build(lines)]))
        # Each red command says so as it ends: its exit, log and why, never the command line.
        lines = self.out.getvalue().splitlines()
        self.assertEqual(lines[:2], [f'FAIL exit-1/run (exit 1)  log: {g.artifacts / "exit-1/run.log"}',
                                     '  Build Summary: 1/1 steps succeeded'])
        self.assertIn('FAIL no-summary/run (exit 0)  log: ', lines[-2])
        self.assertIn('expected one Build Summary: verdict, got 0', lines[-1])

    def test_build_wall_cap_wraps_the_command_after_admission(self):
        g = self.driver()
        g.run('release-build', 'run', ['true'], kind='build')
        log = g.artifacts / 'release-build/run.log'
        cmd = shlex.split(log.read_text().splitlines()[0][2:])
        self.assertEqual(cmd[:3], ['nice', '-n', '19'])
        self.assertEqual(cmd[3:5], [str(self.root / 'scope'), '/usr/bin/time'])
        self.assertEqual(cmd[10:], ['timeout', '--verbose', '--kill-after=8s', '1h', 'true'])

    def test_build_wall_cap_stops_a_stalled_command(self):
        g = self.driver()
        with patch('batch.BUILD_WALL_CAP', '0.05s'):
            step = g.run('release-build', 'run', ['sleep', '1'], kind='build')
        self.assertEqual(step.rc, 124)
        self.assertIn('sending signal TERM', (g.artifacts / 'release-build/run.log').read_text())

    def test_a_passing_command_prints_nothing_unless_verbose(self):
        self.assertTrue(self.driver().check('quiet', ['true'], validate=lambda _: []))
        self.assertEqual(self.out.getvalue(), '')
        g = self.driver(verbose=True)
        self.assertTrue(g.check('loud', ['true'], validate=lambda _: []))
        log = g.artifacts / 'loud/run.log'
        self.assertEqual(self.out.getvalue(), f'loud/run: test (log: {log})\nloud/run: exit 0\n')

    def test_excerpt_prefers_failure_lines_else_the_tail(self):
        log = self.root / 'x.log'
        log.write_text('$ cmd\nnoise\n\nFAIL  hello\nmore\nerror[E1]: bad\nthread 9 panic: oops\nlast\n')
        self.assertEqual(verdicts.excerpt(log, 2), ['error[E1]: bad', 'thread 9 panic: oops'])
        self.assertEqual(verdicts.excerpt(log, 9), ['FAIL  hello', 'error[E1]: bad', 'thread 9 panic: oops'])
        self.assertEqual(verdicts.excerpt(log, 2, pick=None), ['thread 9 panic: oops', 'last'])
        log.write_text('$ cmd\nfirst\nsecond\n')
        self.assertEqual(verdicts.excerpt(log, 5), ['first', 'second'])

    def test_fresh_check_cannot_accept_leftover_evidence(self):
        evidence = self.root / 'probe.tsv'
        g = self.driver()
        self.assertTrue(g.check('test', ['true'], validate=lambda _: [], evidence=(evidence,),
                                prepare=lambda: evidence.write_text('prior invocation\n')))
        retry = self.driver()
        self.assertFalse(retry.check('test', ['true'], validate=lambda _: [], evidence=(evidence,)))
        self.assertTrue(retry.failed('test'))

    def matrix_compiler(self, g):
        kova = g.candidate
        kova.parent.mkdir(parents=True)
        kova.write_text(r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
if sys.argv[1] == '--version':
    print('kova')
elif sys.argv[1] == 'check':
    assert sys.argv[2] == '--internal-check-batch'
    for i, path in enumerate(sys.argv[3:]):
        assert sys.stdin.readline() == '\n'
        codes = [] if 'spawn e->observe(text_copy)' in Path(path).read_text() else ['same-value']
        if reports := os.environ.get('KOVA_INTERNAL_FACTS_CENSUS'):
            checked = dict(expected=1, exported=1, validated=1, rows=2, actions=1)
            profile = dict(check_cpu_ns=10, obligation_bodies=1, obligation_edges=2, obligation_transitions=3)
            report = dict(input=str(Path(path).parent), profile=profile,
                          counts=dict(checked=checked, specialized=dict.fromkeys(checked, 0)))
            for n in range(2):  # Include a recheck before publishing the verdict.
                (Path(reports) / f'{i}-{n}.json').write_text(json.dumps(report))
        print(json.dumps(dict(index=i, status=len(codes), codes=codes, output='')), flush=True)
else:
    assert sys.argv[1] == 'test' and '--internal-verify-lowered' in sys.argv
    files = list(Path('.').rglob('*.test.kova'))
    for f in files:
        print(f'pass  {f} "same call"')
    print(f'{len(files)} tests: {len(files)} passed, 0 failed')
''')
        kova.chmod(0o755)
        return kova

    def test_matrix_census_binds_each_verdict_to_all_its_reports(self):
        lane = 'facts-matrix'
        g = self.driver()
        g.config.update(development_roles('full', lane))
        kova = self.matrix_compiler(g)
        kova.with_name('kova-runtime').mkdir()
        g.candidate_env = {'KOVA_SELFHOST_RUNTIME_BIN': str(kova.parent)}
        run = g.run

        def small(lane, label, argv, **kwargs):
            if label == 'generate':
                argv = [*argv, '--matrix', 'same-call', '--only', 'same_call_route_spawn']
            else:
                self.assertIn('--verdict-only', argv)
                self.assertEqual(argv[argv.index('--seconds') + 1], '520')
                self.assertEqual(argv[argv.index('-j') + 1], '3')
                self.assertEqual(argv[argv.index('--kova') + 1], kova)
                if label == 'token-0':
                    return Step(lane, label, 75, 1, 1, [])
            return run(lane, label, argv, **kwargs)

        checks = {}
        with patch.object(g, 'run', side_effect=small), patch('batch.verify_switch.runtime', return_value=g.candidate_env):
            soundness_checks(g, lambda lane: kova, checks, {lane})
            self.assertTrue(checks[lane](), self.out.getvalue())
        work = g.artifacts / lane
        reports = work / 'reports'
        generation, completion = (step.summary for step in g.receipts[lane])

        def errors():
            return soundness_coverage(work / 'receipts', work / 'inventory.json', kova, False,
                                      facts=(reports, generation, completion))

        self.assertFalse(errors())
        self.assertEqual(len(list(reports.iterdir())), 4)
        report = reports / '0-0.json'
        text = report.read_text()
        report.unlink()
        self.assertTrue(errors())
        report.write_text((reports / '1-0.json').read_text())
        self.assertTrue(errors())
        report.write_text(text.replace('"validated": 1', '"validated": 0'))
        self.assertTrue(errors())
        report.write_text(text)
        with sqlite3.connect(work / 'receipts/packed.sqlite3') as db:
            db.execute("UPDATE receipt SET data = replace(data, 'same-value', 'moved')")
            db.commit()
            self.assertIn('wrong matrix verdict', str(errors()))
            db.execute("UPDATE receipt SET data = replace(data, 'moved', 'same-value')")
        self.assertFalse(errors())
        completion.pop()
        self.assertTrue(errors())
        with sqlite3.connect(work / 'receipts/packed.sqlite3') as db:
            db.execute('DELETE FROM receipt WHERE id = (SELECT id FROM receipt LIMIT 1)')
        self.assertIn('missing rows', str(errors()))

    def test_whole_matrix_checks_generated_keys_modes_and_resumed_receipts(self):
        g = self.driver()
        g.config.update(development_groups=['matrix'])
        kova = self.matrix_compiler(g)
        run = g.run

        def small(lane, label, argv, **kwargs):
            if label == 'generate':
                argv = [*argv, '--matrix', 'same-call', '--only', 'same_call_route_spawn']
            if label.startswith('token-'):
                self.assertIn('--verify-lowered', argv)
                self.assertEqual(argv[argv.index('--slice') + 1], 'next')
                self.assertEqual(kwargs, {'kind': 'cases', 'suite_cap': True})
            if label == 'token-0':  # Stop between the two passes.
                step = run(lane, label, [*argv, '--verdict-only'], **kwargs)
                self.assertEqual(step.rc, 0, self.out.getvalue())
                step.rc = 75
                return step
            return run(lane, label, argv, **kwargs)

        serial = {}
        with patch.object(g, 'run', side_effect=small) as commands:
            soundness_checks(g, lambda lane: kova, serial, {'matrix'})
            self.assertTrue(serial['matrix'](), self.out.getvalue())
        self.assertEqual([c.args[1] for c in commands.call_args_list], ['generate', 'token-0', 'token-1', 'merge'])
        receipts = g.artifacts / 'matrix/receipts'
        inventory = g.artifacts / 'matrix/inventory.json'
        plan = receipts / 'plan.json'
        coverage = receipts / 'coverage.json'
        def duplicate(report, field):
            report[field][1] = report[field][0]

        for path, corrupt in (
            (plan, lambda p: duplicate(p, 'rows')),
            (plan, lambda p: p.update(mode='heap')),
            (coverage, lambda c: duplicate(c, 'covered')),
            (coverage, lambda c: c.update(missing=['lost'])),
            (coverage, lambda c: c.update(unexpected_runs=['extra'])),
            (coverage, lambda c: next(iter(c['groups'].values()))['runs'].pop('address')),
            (coverage, lambda c: next(iter(c['groups'].values()))['runs'].pop('thread')),
            (coverage, lambda c: next(iter(c['groups'].values()))['runs']['heap'].update(flags=[])),
            (coverage, lambda c: next(iter(c['rows'].values())).update(outcome='fail')),
        ):
            before = path.read_text()
            data = json.loads(before)
            corrupt(data)
            path.write_text(json.dumps(data))
            self.assertTrue(soundness_coverage(receipts, inventory, kova, True))
            path.write_text(before)
        with sqlite3.connect(receipts / 'packed.sqlite3') as db:
            key, raw = db.execute("SELECT id, data FROM receipt WHERE kind = 'check' LIMIT 1").fetchone()
            result, fields = json.loads(raw)
            result[2] = 'reject' if fields else 'accept'
            update = "UPDATE receipt SET data = ? WHERE kind = 'check' AND id = ?"
            db.execute(update, (json.dumps([result, fields]), key))
            db.commit()
            self.assertIn('wrong verdict receipt', soundness_coverage(receipts, inventory, kova, True)[0])
            db.execute(update, (raw, key))
            db.execute("DELETE FROM receipt WHERE kind = 'run'")
        self.assertIn('missing soundness receipts', soundness_coverage(receipts, inventory, kova, True))

    def test_hand_probes_require_each_standalone_mode_and_expected_outcome(self):
        g = self.driver()
        g.config.update(development_groups=['hand-probes'])
        kova = g.candidate
        kova.parent.mkdir(parents=True)
        kova.write_text(r'''#!/usr/bin/env python3
import json, sys
from pathlib import Path
if sys.argv[1] == '--version':
    print('kova')
elif sys.argv[1] == 'check':
    assert sys.argv[2] == '--internal-check-batch'
    for i, path in enumerate(sys.argv[3:]):
        assert sys.stdin.readline() == '\n'
        codes = ['borrowed'] if 'reject' in Path(path).read_text() else []
        print(json.dumps(dict(index=i, status=len(codes), codes=codes, output='')), flush=True)
else:
    assert sys.argv[1] == 'test' and '--internal-verify-lowered' in sys.argv
    if 'panic' in Path('p.test.kova').read_text():
        print('FAIL  p.test.kova "p"\n      panic: stale at x:1:2\n1 tests: 0 passed, 1 failed')
        sys.exit(1)
    print('pass  p.test.kova "p"\n1 tests: 1 passed, 0 failed')
''')
        kova.chmod(0o755)
        tools = self.root / 'tools/soundness'
        probes = tools / 'probes'
        probes.mkdir(parents=True)
        for name, expected in [('task', 'accept spawn work'), ('bad', 'reject[borrowed]'), ('trap', 'panic')]:
            (probes / f'{name}.kova').write_text(f'// expect: {expected}\n')
        for script in ('run.py', 'packed.py', 'packs.py', 'driver.py', 'slices.py'):
            (tools / script).symlink_to(ROOT / 'tools/soundness' / script)
        serial = {}
        with patch('batch.ROOT', self.root):
            soundness_checks(g, lambda lane: kova, serial, {'hand-probes'})
        self.assertTrue(serial['hand-probes'](), self.out.getvalue())
        receipts = g.artifacts / 'hand-probes'
        coverage = receipts / 'coverage.json'
        report = json.loads(coverage.read_text())
        self.assertEqual(report['rows']['bad']['outcome'], 'expected-reject')
        self.assertEqual(set(report['groups']['row:trap']['runs']), {'heap', 'address'})
        report['groups']['row:task']['runs'].pop('thread')
        coverage.write_text(json.dumps(report))
        errors = soundness_coverage(receipts, receipts / 'inventory.json', kova, True, probes=probes)
        self.assertIn('wrong soundness modes', errors[0])

    def test_hand_probes_preserve_receipts_without_accepting_red_or_incomplete_runs(self):
        for rc, missing in ((0, 0), (1, 0), (75, None), (124, None), (0, 1)):
            with self.subTest(rc=rc, missing=missing):
                g = self.driver()
                g.config.update(base='main', slowest=1)
                work = g.tmp / 'hand-probes'
                kova = g.prefix / 'bin/kova'
                kova.parent.mkdir(parents=True, exist_ok=True)
                kova.write_text('#!/bin/sh\necho kova\n')
                kova.chmod(0o755)
                tools = self.root / 'tools/soundness'
                tools.mkdir(parents=True, exist_ok=True)
                programs = '2 programs: ' + ('expected-reject 1, pass 1' if rc == 0 else 'fail 1, pass 1')
                coverage = f'coverage: {2 - (missing or 0)} covered, {missing} missing, 0 unexpected, 0 unexpected_runs, 1 groups'
                (tools / 'run.py').write_text(f'''
from pathlib import Path
import sys
assert sys.argv[1:] == {[str(tools / 'probes'), '--work', str(work), '--kova', str(kova), '--seconds', '560', '-j', '2']!r}
work = Path(sys.argv[3])
logs = work / '.receipts/logs'
logs.mkdir(parents=True)
if {rc}:
    (logs / 'probe.out').write_text('probe output')
if {missing!r} is not None:
    (work / 'coverage.json').write_text('{{}}')
    (work / 'results.tsv').write_text('results')
    print({coverage!r} + '; ' + str(work / 'coverage.json'))
    print({programs!r})
raise SystemExit({rc})
''')
                serial = {}
                with patch('batch.ROOT', self.root):
                    soundness_checks(g, lambda lane: kova, serial, {'hand-probes'})
                # Even a clean summary with exit zero cannot replace the mode receipts.
                self.assertFalse(serial['hand-probes']())
                self.assertTrue(g.failed('hand-probes'))
                artifacts = g.artifacts / 'hand-probes'
                self.assertIn(f" {self.root / 'scope'} ", (artifacts / 'run.log').read_text())
                self.assertIn('timeout --verbose --kill-after=8s 30m', (artifacts / 'run.log').read_text())
                g.report()
                if missing is not None:
                    self.assertTrue((artifacts / 'coverage.json').is_file())
                    self.assertTrue((artifacts / 'results.tsv').is_file())
                    self.assertIn(programs, (self.root / 'REPORT.md').read_text())
                if rc:
                    self.assertEqual((artifacts / 'logs/probe.out').read_text(), 'probe output')

    def failed_single_lane(self, lane, steps):
        directory = Path(self.enterContext(TemporaryDirectory(dir=self.root)))
        cfg = dict(tier='main', base='base', lanes={lane: []}, compiler='development', only=lane,
                   ownership_fuzz=1, tls_suites=False)
        g = Gate(directory, cfg, 'commit')
        g.tools = {}
        with (patch.object(target_cases(), 'host_target', return_value='linux-x86_64'),
              patch('batch.Support.at', return_value=Support(False, False)), patch('batch.dispatch', sequential),
              patch.object(g, 'run', side_effect=steps) as run):
            batch(g)
        self.assertTrue(g.failed(lane))
        self.assertEqual(run.call_count, len(steps))
        return g.tmp / 'candidate/bin/kova', [call.args[2] for call in run.call_args_list]

    def test_standalone_docs_checks_integration_and_blocks_with_the_candidate(self):
        steps = [Step('check-docs', 'integration', 0, 1, 1, []),
                 Step('check-docs', 'run', 0, 1, 1, ['check_docs: 3 files, 5 blocks checked, 1 failed'])]
        candidate, commands = self.failed_single_lane('check-docs', steps)
        self.assertEqual(commands, [[sys.executable, ROOT / 'tools' / script, candidate]
                                    for script in ('check_docs_integration.py', 'check_docs.py')])

    def test_single_fuzz_lanes_require_progress_and_complete_seed_coverage(self):
        declines = 'declines: 1 programs: 1 declined as recorded, 0 not; 1 CPU-s, 1 s wall'
        short = ('value-fuzz: generator abc, seeds 0..1: 2 programs, 2 passed, 0 declined (known), '
                 '0 findings, 0 slips; 1 CPU-s, 1 s wall')
        stalled = 'fuzz: generator abc, seeds 0..0: 1 programs, 1 accepted (pass 1), 0 findings; 1 CPU-s, 1 s wall'
        for lane, summaries in (('ownership-fuzz', [[stalled, 'fuzz: the next run starts at --start 0']]),
                                ('value-fuzz', [[]]),
                                ('value-fuzz', [[declines], [short, 'value-fuzz: the next run starts at --start 2']])):
            with self.subTest(lane=lane, summaries=summaries):
                steps = [Step(lane, 'run', 0, 1, 1, lines) for lines in summaries]
                candidate, commands = self.failed_single_lane(lane, steps)
                for argv in commands:
                    self.assertEqual(argv[argv.index('--kova') + 1], candidate)
                if len(commands) == 2:
                    seeds = commands[1]
                    self.assertEqual(seeds[seeds.index('--seeds') + 1], '0..999')

    def test_ownership_fuzz_blocks_on_findings_not_declines(self):
        verdict = ('fuzz: generator abc, seeds 0..9: 10 programs, 4 accepted (pass 2, unsupported 2), '
                   '{findings} findings; 9 CPU-s, 300 s wall')
        declines = ['fuzz: native declines (not findings): 2 programs, 1 reasons',
                    'fuzz: declined 2 (seed 3): native spawn read borrow needs an addressable backing place']
        for rc, findings, ok in ((0, 0, True), (2, 0, True), (1, 1, False), (2, 1, False), (1, 0, False),
                                   (3, 0, False)):
            with self.subTest(rc=rc, findings=findings):
                # A stand-in fuzz.py: its summary and exit status, through the real command runner.
                tools = self.root / f'tools-{rc}-{findings}'
                tools.mkdir()
                lines = [verdict.format(findings=findings), *declines, 'fuzz: the next run starts at --start 10']
                (tools / 'fuzz.py').write_text(f'print(*{lines!r}, sep="\\n")\nraise SystemExit({rc})\n')
                g = self.driver()
                g.config.update(base='main', slowest=1)
                self.assertEqual(ownership_fuzz(g, Path('/kova'), tools, 1), ok)
                self.assertEqual(g.failed('ownership-fuzz'), not ok)
                g.report()
                report = (self.root / 'REPORT.md').read_text()
                self.assertIn(f'### ownership-fuzz: {"pass" if ok else "FAIL"}', report)
                for line in lines:
                    self.assertIn(line, report)

    def test_ownership_fuzz_chunks_run_side_by_side_each_from_its_own_seed(self):
        # A stand-in fuzz.py: each chunk waits for the other two to start, then reports its seeds.
        tools = self.root / 'tools-side-by-side'
        tools.mkdir()
        (tools / 'fuzz.py').write_text(
            'import pathlib, sys, time\n'
            'a = int(sys.argv[sys.argv.index("--start") + 1])\n'
            f'marks = pathlib.Path({str(self.root)!r})\n'
            '(marks / f"started-{a}").touch()\n'
            'deadline = time.monotonic() + 5\n'
            'while len(list(marks.glob("started-*"))) < 3:\n'
            '    if time.monotonic() > deadline:\n'
            '        raise SystemExit(9)\n'
            '    time.sleep(0.01)\n'
            f'findings = int(a == {OWNERSHIP_FUZZ_STRIDE})\n'
            'print(f"fuzz: generator abc, seeds {a}..{a + 9}: 10 programs, 4 accepted (pass 4), {findings} findings; '
            '9 CPU-s, 300 s wall")\n'
            'print(f"fuzz: the next run starts at --start {a + 10}")\n'
            'raise SystemExit(findings)\n')
        g = self.driver()
        g.config.update(base='main', slowest=1)
        self.assertFalse(ownership_fuzz(g, Path('/kova'), tools, 3))
        verdict, failures = g.verdicts['ownership-fuzz']
        self.assertEqual(verdict, 'FAIL')
        self.assertTrue(failures and all(f.startswith('chunk-2: ') for f in failures), failures)
        g.report()
        report = (self.root / 'REPORT.md').read_text()
        for i in range(3):
            self.assertIn(f'seeds {i * OWNERSHIP_FUZZ_STRIDE}..{i * OWNERSHIP_FUZZ_STRIDE + 9}', report)

    def test_value_fuzz_blocks_on_findings_slips_and_changed_declines_not_known_declines(self):
        last = int(VALUE_FUZZ_SEEDS.split('..')[1])
        verdict = (f'value-fuzz: generator abc, seeds 0..{last}: {last + 1} programs, 5 passed, 2 declined (known), '
                   '{findings} findings, {slips} slips; 9 CPU-s, 30 s wall')
        known = 'value-fuzz: declined 2 (seed 3): decline: a reason (repro: declines/a_shape)'
        for rc, findings, slips, declines_rc, ok in ((0, 0, 0, 0, True), (2, 0, 0, 0, True), (1, 1, 0, 0, False),
                                                     (3, 0, 1, 0, False), (2, 0, 0, 1, False), (1, 0, 0, 0, False)):
            with self.subTest(rc=rc, findings=findings, slips=slips, declines_rc=declines_rc):
                # A stand-in value_fuzz.py: the decline set's summary, then the run's, through the real runner.
                tools = self.root / f'tools-{rc}-{findings}-{slips}-{declines_rc}'
                tools.mkdir()
                lines = [verdict.format(findings=findings, slips=slips), known,
                         f'value-fuzz: the next run starts at --start {last + 1}']
                set_line = f'declines: 31 programs: {31 - declines_rc} declined as recorded, {declines_rc} not; 3 CPU-s, 2 s wall'
                (tools / 'value_fuzz.py').write_text(
                    'import sys\n'
                    f'if sys.argv[1] == "declines":\n    print({set_line!r})\n    raise SystemExit({declines_rc})\n'
                    f'print(*{lines!r}, sep="\\n")\nraise SystemExit({rc})\n')
                g = self.driver()
                g.config.update(base='main', slowest=1)
                self.assertEqual(value_fuzz(g, Path('/kova'), tools, 0), ok)
                self.assertEqual(g.failed('value-fuzz'), not ok)
                g.report()
                report = (self.root / 'REPORT.md').read_text()
                self.assertIn(f'### value-fuzz: {"pass" if ok else "FAIL"}', report)
                self.assertIn(set_line, report)

    def test_full_value_fuzz_starts_at_a_seed_that_moves_each_day(self):
        import datetime
        from batch import plan, value_fuzz_start
        day = datetime.date(2026, 12, 3)
        start = value_fuzz_start(day)
        self.assertNotEqual(start, value_fuzz_start(day + datetime.timedelta(days=1)))
        cfg = {'base': 'base', 'lanes': {'value-fuzz': ['full']}, 'full': True,
               'value_fuzz_start': start}
        self.assertIn(f'from seeds {start}, {start + VALUE_FUZZ_STRIDE};',
                      plan(cfg, Support(test_slow=True, probe_tier=True))['value-fuzz'][1])
        # A stand-in value_fuzz.py whose run reports the seeds it was given.
        tools = self.root / 'tools-start'
        tools.mkdir()
        (tools / 'value_fuzz.py').write_text(
            'import sys\n'
            'if sys.argv[1] == "declines":\n'
            '    print("declines: 0 programs: 0 declined as recorded, 0 not; 1 CPU-s, 1 s wall")\n'
            '    raise SystemExit(0)\n'
            'a = int(sys.argv[sys.argv.index("--start") + 1])\n'
            'print(f"value-fuzz: generator abc, seeds {a}..{a + 9}: 10 programs, 10 passed, 0 declined (known), '
            '0 findings, 0 slips; 1 CPU-s, 1 s wall")\n'
            'print(f"value-fuzz: the next run starts at --start {a + 10}")\n')
        g = self.driver()
        g.config.update(base='main', slowest=1)
        self.assertTrue(value_fuzz(g, Path('/kova'), tools, 2, start))
        g.report()
        report = (self.root / 'REPORT.md').read_text()
        self.assertIn(f'seeds {start}..{start + 9}', report)
        # The chunks run side by side, the second from its own seed.
        self.assertIn(f'seeds {start + VALUE_FUZZ_STRIDE}..{start + VALUE_FUZZ_STRIDE + 9}', report)

    def test_matrix_stops_on_stall_but_progress_resets_the_count(self):
        g = self.driver()
        summary = [
            ['verdict: 0 rows; 559.00 s wall; 0.00 s child CPU'],
            ['execution: 1 group-mode receipts; 559.00 s wall; 0.01 s child CPU'],
            [],  # No phase report when the token stops during preparation.
            ['execution: 0 group-mode receipts; 559.00 s wall; 0.00 s child CPU'],
        ]
        steps = [Step('matrix', 'generate', 0, 1, 1, [])]
        steps += [Step('matrix', f'token-{i}', 75, 560, 1, lines) for i, lines in enumerate(summary)]
        def run(lane, label, *args, **kwargs):
            if label == 'token-1':
                receipts = g.artifacts / 'matrix/receipts'
                receipts.mkdir(parents=True)
                with sqlite3.connect(receipts / 'packed.sqlite3') as db:
                    db.execute('CREATE TABLE receipt (kind TEXT)')
                    db.execute("INSERT INTO receipt VALUES ('run')")
            return next(pending)

        pending = iter(steps)
        with patch.object(g, 'run', side_effect=run) as commands:
            self.assertFalse(matrix(g, Path('/kova'), Path('/tools')))
        self.assertEqual([call.args[1] for call in commands.call_args_list], [s.label for s in steps])
        self.assertIn('no new matrix receipts in two consecutive incomplete tokens',
                      (self.root / 'matrix/failed').read_text())

    def test_matrix_rejects_empty_completion_and_invented_progress(self):
        for rc, lines in [(0, []), (0, ['verdict: 0 rows;', 'execution: 0 group-mode receipts;']),
                          (75, ['verdict: 1 rows;'])]:
            g = self.driver()
            steps = [Step('matrix', 'generate', 0, 1, 1, []), Step('matrix', 'token-0', rc, 1, 1, lines)]
            with patch.object(g, 'run', side_effect=steps):
                self.assertFalse(matrix(g, Path('/kova'), Path('/tools')))
            self.assertIn('invalid matrix window', (self.root / 'matrix/failed').read_text())

    def test_full_sweep_records_each_chunk_and_scopes_its_runtime(self):
        g = self.driver()
        g.config.update(tier='full', development_groups=['release-compile', 'bench'])
        g.candidate.parent.mkdir(parents=True)
        g.candidate.symlink_to(sys.executable)
        key = 'KOVA_SELFHOST_RUNTIME_ID'
        g.env.pop(key, None)
        g.candidate_env = {key: 'bound'}
        lane = 'release-compile'
        digest = verdicts.compiler_digest(g.candidate)
        for label in ('retry', 'next'):
            step = g.run(lane, label, [g.candidate, '-c', f'import os; assert os.environ["{key}"] == "bound"',
                                      '--verify-lowered'])
            self.assertEqual(step.rc, 0)
            status = g.artifacts / lane / f'{label}.status.json'
            self.assertEqual(json.loads(status.read_text())['compiler_sha256'], digest)
        step = g.run('bench-example', 'run', [g.candidate, '-c', f'import os; assert os.environ["{key}"] == "bound"',
                                              '--verify-lowered'], env={key: 'poison'})
        self.assertEqual(step.rc, 0)
        status = g.artifacts / 'bench-example/run.status.json'
        self.assertEqual(json.loads(status.read_text())['compiler_sha256'], digest)
        step = g.run('cases', 'ordinary', [sys.executable, '-c', f'import os; assert "{key}" not in os.environ'])
        self.assertEqual(step.rc, 0)

    def test_previous_pass_never_supplies_a_verdict(self):
        flag = self.root / 'flag'
        flag.touch()
        argv = ['test', '-f', flag]
        self.assertTrue(self.driver().check('external', argv, validate=lambda _: []))
        flag.unlink()
        self.assertFalse(self.driver().check('external', argv, validate=lambda _: []))


if __name__ == '__main__':
    unittest.main()
