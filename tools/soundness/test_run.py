"""Pure-Python driver and receipt tests. No Kova executable is used."""

import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True

import packed
from driver import COLUMNS, Stop, batch_record, run_result
from packs import classify, shape
import slices

HERE = Path(__file__).resolve().parent

# Python stand-in: log calls, then use the comment in each synthetic source as its behaviour.
FAKE = r'''#!/usr/bin/env python3
import json, os, signal, sys, time
from pathlib import Path
args = sys.argv[1:]

def note(parts):
    with open(os.environ['FAKE_LOG'], 'a') as log:
        log.write(' '.join(parts) + '\n')

def mode_in(pkg):
    f, = pkg.glob('*.test.kova')
    mode = f.read_text().splitlines()[0].split()[1]
    reports = os.environ.get('KOVA_INTERNAL_FACTS_CENSUS')
    if reports and mode != 'nocensus':
        report = Path(reports) / f'{os.getpid()}-{mode}.json'
        # Cut the batch mid-write, but the standalone retry after writing a complete report.
        cut = mode == 'stopalone' and args[1] == '--internal-check-batch'
        report.write_text('' if cut or mode == 'emptycensus' else json.dumps(mode))
    return mode

def check(mode):
    if mode.startswith('reject:'):
        codes = mode[7:].split('+')
        return 1, codes, ''.join(f'p.test.kova:1:1: error[{code}]: rejected\n' for code in codes)
    if mode in ('slowcheck', 'cutcheck', 'stopalone') and not os.environ.get('FAKE_RESUME'):
        time.sleep(6)
    if mode == 'workcheck':
        time.sleep(1.1)
    if mode == 'crashcheck':
        sys.exit(3)
    return 0, [], ''

if args[0] == 'check':
    if args[1] == '--internal-check-batch':
        for i, target in enumerate(map(Path, args[2:])):
            assert sys.stdin.buffer.read(1) == b'\n'
            assert target.name == 'p.test.kova'
            assert target.parent.parent == Path(os.environ['TMPDIR'])
            mode = mode_in(target.parent)
            note(['batch', mode])
            if mode in ('cutcheck', 'stopalone'):
                os.kill(os.getppid(), signal.SIGTERM)  # End this slice while the check is in flight.
            if mode == 'shortreport':
                print(json.dumps(dict(index=i, status=1, codes=['syntax'], output='')), end='', flush=True)
                sys.exit(0)
            if mode in ('tracecheck', 'crashcheck'):
                print('compiler stderr', file=sys.stderr, flush=True)
            if mode == 'crashcheck':
                target.write_text('// good\n')  # The standalone replay must restore the original source.
            status, codes, output = check(mode)
            print(json.dumps(dict(index=i, status=status, codes=codes, output=output)), flush=True)
        sys.exit(0)
    assert args[1] == 'p.test.kova'
    mode = mode_in(Path('.'))
    note(['check', mode])
    if mode == 'stopalone' and not os.environ.get('FAKE_RESUME'):
        os.kill(os.getppid(), signal.SIGTERM)
    status, _, output = check(mode)
    sys.stdout.write(output)
    sys.exit(status)

files = sorted(Path('.').rglob('*.test.kova'))
assert files
modes = [p.read_text().splitlines()[0].split()[1] for p in files]
note([*(a for a in args[:-1] if not a.startswith('--internal-test-timeout=')), *modes])
assert any(a.startswith('--internal-test-timeout=') for a in args)
if 'buildfail' in modes:
    sys.exit(1)
passed = failed = blocked = 0
for f, mode in zip(files, modes):
    label = f'{f} "p"'
    if mode == 'slowrun' and not os.environ.get('FAKE_RESUME'):
        time.sleep(6)
    if mode == 'blocked':
        print('p.test.kova:3:4: native test blocked in f: a shape\t' + label, file=sys.stderr)
        blocked += 1
    elif mode in ('panic', 'expect', 'asan', 'timeout', 'crash', 'nonzero'):
        print('FAIL  ' + label)
        print({'panic': '      panic: stale at x:1:2', 'expect': '      panic: expect failed at x:1:2',
               'asan': '      ==1==ERROR: AddressSanitizer: heap-use-after-free',
               'timeout': '      test timed out', 'crash': '      killed by signal 11',
               'nonzero': '      exited with code 9'}[mode])
        failed += 1
    else:
        print('pass  ' + label)
        passed += 1
n = passed + failed
print(f'{n} tests: {passed} passed, {failed} failed')
sys.exit(1 if failed else 125 if blocked else 0)
'''


class Matrix(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix='kova-test-run-', dir='/var/tmp')
        self.addCleanup(tmp.cleanup)
        self.tmp = Path(tmp.name)
        self.fake = self.tmp / 'fake-driver'
        self.fake.write_text(FAKE)
        self.fake.chmod(0o755)
        self.log = self.tmp / 'calls.log'
        self.rows = self.tmp / 'rows'
        self.receipts = self.tmp / 'receipts'

    def row(self, name, mode, expect='accept', spawn=False):
        d = self.rows / name
        d.mkdir(parents=True)
        (d / 'p.test.kova').write_text(f'// {mode}\ntest "p" {{\n' + ('    spawn a()\n' if spawn else '') + '}\n')
        (d / 'expect').write_text(f'{expect} why\nid={name}\n')

    def run_cli(self, *args, resume=False, **extra):
        env = dict(os.environ, FAKE_LOG=str(self.log), **extra)
        if resume:
            env['FAKE_RESUME'] = '1'
        base = ['merge', self.receipts] if args == ('merge',) else [self.rows, '--kova', self.fake, *args]
        return subprocess.run([sys.executable, '-B', str(HERE / 'run.py'), *map(str, base)],
                              capture_output=True, text=True, env=env, timeout=15)

    def assert_status(self, want, result):
        self.assertEqual(want, result.returncode, result.stdout + result.stderr)

    def results(self, directory):
        lines = (directory / 'results.tsv').read_text().splitlines()
        self.assertEqual('\t'.join(COLUMNS), lines[0])
        return {r[0]: (r[5], r[6]) for r in map(lambda line: line.split('\t'), lines[1:])}

    def test_checks_all_then_packs_and_propagates_failure(self):
        self.row('a_good', 'good')
        self.row('b_bad', 'asan')
        self.row('c_same_bad', 'asan')
        self.row('d_reject', 'reject:move-item', 'reject[move-item]')
        self.row('e_spawn', 'spawned', spawn=True)
        self.assert_status(1, self.run_cli())
        calls = self.log.read_text().splitlines()
        self.assertTrue(all(line.startswith('batch ') for line in calls[:5]), calls)
        self.assertCountEqual([
            'test --internal-checked-heap good asan spawned',
            'test --sanitize good asan spawned',
            'test --sanitize=thread spawned',
        ], calls[5:])
        self.assertEqual({
            'a_good': ('pass', 'ok'), 'b_bad': ('fail', 'RUNFAIL'), 'c_same_bad': ('fail', 'RUNFAIL'),
            'd_reject': ('expected-reject', 'ok'), 'e_spawn': ('pass', 'ok'),
        }, self.results(self.rows))
        coverage = json.loads((self.rows / 'coverage.json').read_text())
        key = coverage['rows']['b_bad']['group']
        self.assertEqual(key, coverage['rows']['c_same_bad']['group'])
        self.assertIsNone(coverage['rows']['d_reject']['group'])
        self.assertEqual([], coverage['missing'])
        receipt = coverage['groups'][key]['runs']['address']
        self.assertEqual('b_bad', receipt['representative'])
        self.assertIn('src/row_1/p.test.kova "p"\tb_bad',
                      (self.rows / '.receipts/logs' / receipt['log']).read_text())

    def test_test_failure_does_not_fail_its_pack_mate(self):
        self.row('a', 'good')
        for name in ('timeout', 'crash', 'nonzero'):
            self.row(name, name)
        self.assert_status(1, self.run_cli('--backend', 'checked-heap'))
        self.assertEqual({
            'a': ('pass', 'ok'), 'timeout': ('fail', 'RUNFAIL'),
            'crash': ('fail', 'RUNFAIL'), 'nonzero': ('fail', 'RUNFAIL'),
        }, self.results(self.rows))
        self.assertIn('heap:timeout', (self.rows / 'results.tsv').read_text())

    def test_pack_build_failure_fails_all_members(self):
        self.row('a', 'good')
        self.row('b', 'buildfail')
        self.assert_status(1, self.run_cli('--backend', 'checked-heap'))
        self.assertEqual({'a': ('fail', 'RUNFAIL'), 'b': ('fail', 'RUNFAIL')}, self.results(self.rows))

    def test_verdict_and_runtime_failures(self):
        for name, mode, expect in (
            ('a_hole', 'good', 'reject'), ('b_strict', 'reject:move-item', 'accept'),
            ('c_slip', 'reject:syntax', 'reject'), ('d_wrong_code', 'reject:move-item', 'reject[view-store]'),
            ('e_alternative', 'reject:move-item', 'reject[view-store|move-item]'),
            # A code outside the ownership verdicts beside the expected one.
            ('i_removed_form', 'reject:move-item+arm-pass', 'reject[move-item]'),
            ('j_named', 'reject:unmet-constraint', 'reject[unmet-constraint]'),
            ('k_undecided', 'reject:cannot-check', 'reject[view-store]'), ('l_undecided', 'reject:cannot-check', 'accept'),
            ('f_panic', 'panic', 'panic'), ('g_expect', 'expect', 'panic'), ('h_blocked', 'blocked', 'accept'),
        ):
            self.row(name, mode, expect)
        self.assert_status(1, self.run_cli('--backend', 'checked-heap'))
        self.assertEqual({
            'a_hole': ('fail', 'HOLE'), 'b_strict': ('fail', 'STRICT'), 'c_slip': ('fail', 'SLIP'),
            'd_wrong_code': ('fail', 'SLIP'), 'e_alternative': ('expected-reject', 'ok'),
            'i_removed_form': ('fail', 'SLIP'), 'j_named': ('expected-reject', 'ok'),
            'k_undecided': ('expected-reject', 'ok'), 'l_undecided': ('fail', 'STRICT'),
            'f_panic': ('pass', 'ok'), 'g_expect': ('fail', 'RUNFAIL'), 'h_blocked': ('fail', 'RUNFAIL'),
        }, self.results(self.rows))

    def test_each_row_gets_the_full_check_cap(self):
        self.row('a', 'workcheck')
        self.row('b', 'workcheck')
        result = self.run_cli('--verdict-only', '--timeout', 2, '-j', 1)
        self.assert_status(0, result)
        self.assertIn('2 verdicts: 2 accepted, 0 expected rejects, 0 failed', result.stdout)
        self.assertEqual(['batch workcheck', 'batch workcheck'], self.log.read_text().splitlines())

    def test_timeout_settles_only_the_slow_check_between_good_rows(self):
        self.row('a', 'good')
        self.row('b', 'slowcheck')
        self.row('c', 'good')
        args = ('--receipts', self.receipts, '--verdict-only', '--timeout', 2, '--seconds', 3, '-j', 3)
        result = self.run_cli(*args)
        if result.returncode == 75:  # A busy host may need one more slice.
            result = self.run_cli(*args)
        self.assert_status(1, result)
        self.assertIn('3 verdicts: 2 accepted, 0 expected rejects, 1 failed', result.stdout)
        self.assert_status(1, self.run_cli('merge'))
        self.assertEqual(('fail', 'CHECKTIMEOUT'), self.results(self.receipts)['b'])
        self.assertEqual(1, self.log.read_text().splitlines().count('batch slowcheck'))

    def test_slice_cut_defers_only_the_in_flight_check(self):
        self.row('a', 'good')
        self.row('b', 'cutcheck')
        self.row('c', 'good')
        args = ('--receipts', self.receipts, '--verdict-only', '--timeout', 2, '-j', 1)
        self.assert_status(75, self.run_cli(*args, '--seconds', 3))
        self.assert_status(1, self.run_cli('merge'))
        report = json.loads((self.receipts / 'coverage.json').read_text())
        self.assertEqual(['missing-run', 'missing-verdict', 'missing-verdict'],
                         [report['rows'][r]['outcome'] for r in ('a', 'b', 'c')])
        result = self.run_cli(*args, '--seconds', 60)  # Room for all three rows on a busy host.
        self.assert_status(1, result)
        self.assertIn('3 verdicts: 2 accepted, 0 expected rejects, 1 failed', result.stdout)
        self.assertEqual(['batch good', 'batch cutcheck', 'batch good', 'check cutcheck'],
                         self.log.read_text().splitlines())

    def test_census_keeps_only_completed_checks_across_slice_stops(self):
        self.row('a', 'good')
        self.row('b', 'reject:borrowed', 'reject[borrowed]')
        self.row('c', 'stopalone')
        reports = self.tmp / 'reports'
        reports.mkdir()
        args = ('--receipts', self.receipts, '--verdict-only', '-j', 1)
        for status in (75, 75, 0):  # Interrupted batch, interrupted standalone retry, success.
            result = self.run_cli(*args, resume=status == 0, KOVA_INTERNAL_FACTS_CENSUS=str(reports))
            self.assert_status(status, result)
            if status == 75:
                self.assertIn('incomplete; rerun', result.stdout)
            expected = ['good', 'reject:borrowed'] + (['stopalone'] if status == 0 else [])
            self.assertCountEqual(expected, [json.loads(p.read_text()) for p in reports.glob('*.json')])

    def test_completed_check_requires_readable_census(self):
        for mode in ('nocensus', 'emptycensus'):
            with self.subTest(mode=mode):
                self.rows = self.tmp / mode / 'rows'
                self.row('a', 'good')
                self.row('b', mode)
                reports = self.tmp / mode / 'reports'
                reports.mkdir()
                result = self.run_cli('--verdict-only', '--receipts', self.tmp / mode / 'receipts', '-j', 1,
                                      KOVA_INTERNAL_FACTS_CENSUS=str(reports))
                self.assert_status(2, result)
                self.assertIn('incomplete facts census', result.stderr)
                self.assertEqual(['good'], [json.loads(p.read_text()) for p in reports.glob('*.json')])

    def test_interrupted_retries_rotate_behind_one_another(self):
        self.row('a', 'stopalone')
        self.row('b', 'cutcheck')
        self.row('c', 'good')
        args = ('--receipts', self.receipts, '--verdict-only', '--timeout', 2, '--seconds', 3, '-j', 1)
        for _ in range(3):
            self.assert_status(75, self.run_cli(*args))
        self.assert_status(0, self.run_cli(*args, resume=True))
        self.assertEqual(['batch stopalone', 'batch cutcheck', 'batch good', 'check stopalone',
                          'check cutcheck', 'check stopalone'], self.log.read_text().splitlines())

    def test_stop_and_resume_either_phase(self):
        for slow in ('slowcheck', 'slowrun'):
            with self.subTest(slow=slow):
                self.rows = self.tmp / slow
                self.receipts = self.tmp / f'{slow}-receipts'
                self.log.unlink(missing_ok=True)
                self.row('a', 'good')
                self.row('b', slow)
                common = ('--receipts', self.receipts, '-j', 1, '--backend', 'checked-heap')
                self.assert_status(75, self.run_cli(*common, '--seconds', 2))
                self.assert_status(1, self.run_cli('merge'))
                self.assert_status(0, self.run_cli(*common, resume=True))
                self.assert_status(0, self.run_cli('merge'))
                self.assertEqual(1, self.log.read_text().splitlines().count('batch good'))
                self.assertEqual(2, len(self.results(self.receipts)))

    def test_slices_share_groups_but_not_verdicts(self):
        self.row('a', 'good')
        self.row('b', 'good')
        common = ('--receipts', self.receipts, '--slice-size', 1, '--backend', 'checked-heap')
        self.assert_status(0, self.run_cli(*common, '--slice', 1))
        self.assert_status(1, self.run_cli('merge'))
        self.assert_status(0, self.run_cli(*common, '--slice', 0))
        self.assert_status(0, self.run_cli('merge'))
        self.assertEqual(['batch good', 'test --internal-checked-heap good', 'batch good'],
                         self.log.read_text().splitlines())
        report = json.loads((self.receipts / 'coverage.json').read_text())
        group, = report['groups'].values()
        self.assertEqual('b', group['runs']['heap']['representative'])
        self.row('c', 'good')
        self.assert_status(2, self.run_cli(*common))

    def test_crashed_check_replays_neighbours_from_scratch(self):
        self.row('a', 'good')
        self.row('b', 'crashcheck')
        self.row('c', 'good')
        self.assert_status(1, self.run_cli('--backend', 'checked-heap'))
        self.assertEqual({'a': ('pass', 'ok'), 'b': ('fail', 'CHECKEXIT3'), 'c': ('pass', 'ok')},
                         self.results(self.rows))
        self.assertEqual(['batch good', 'batch crashcheck', 'check crashcheck', 'batch good'],
                         self.log.read_text().splitlines()[:4])

    def test_stderr_is_not_a_batch_frame(self):
        self.row('a', 'tracecheck')
        self.row('b', 'crashcheck')
        self.row('c', 'reject:borrowed', 'reject[borrowed]')
        result = self.run_cli('--verdict-only', '--receipts', self.receipts)
        self.assert_status(1, result)
        self.assertIn('3 verdicts: 1 accepted, 1 expected rejects, 1 failed', result.stdout)
        self.assertEqual(['batch tracecheck', 'batch crashcheck', 'check crashcheck',
                          'batch reject:borrowed'], self.log.read_text().splitlines())

    def test_a_resume_in_a_new_token_window_keeps_its_plan(self):
        self.row('a', 'good')

        def plan(**env):
            return slices.make_plan(self.rows, ['a'], 1, Path(self.fake), 2, env, lambda: False)

        self.assertEqual(plan(KOVA_HEAVY_TOKEN='/w/1.build.holding'), plan(KOVA_HEAVY_TOKEN='/w/2.build.holding'))
        self.assertNotEqual(plan(KOVA_X='1'), plan(KOVA_X='2'))

    def test_cutoff_during_copy_keeps_previous_verdict(self):
        self.row('a', 'good')
        self.row('b', 'good')
        stop = Stop(0)
        plan = {'timeout': 2, 'pack': False, 'inputs_sha256': {
            row: slices.row_digest(self.rows / row, stop.requested) for row in ('a', 'b')
        }}
        runner = packed.Runner(self.rows, self.tmp, self.tmp / 'logs', self.fake,
                               dict(os.environ, FAKE_LOG=str(self.log), TMPDIR=str(self.tmp)), stop, plan)

        def cut_second_copy(row, pkg):
            if row == 'b':
                stop.event.set()
            packed.Runner.copy_row(runner, row, pkg)

        runner.copy_row = cut_second_copy
        entries, retry = runner.check(('a', 'b'), False)
        self.assertEqual(['a'], list(entries))
        self.assertIsNone(retry)  # No check was in flight at the cutoff.
        self.assertEqual(['batch good'], self.log.read_text().splitlines())

    def test_incomplete_batch_frame_replays_only_its_row(self):
        self.row('a', 'good')
        self.row('b', 'shortreport')
        self.row('c', 'reject:borrowed', 'reject[borrowed]')
        result = self.run_cli('--verdict-only', '--receipts', self.receipts)
        self.assert_status(0, result)
        self.assertIn('3 verdicts: 2 accepted, 1 expected rejects, 0 failed', result.stdout)
        self.assertEqual(['batch good', 'batch shortreport', 'check shortreport',
                          'batch reject:borrowed'], self.log.read_text().splitlines())

    def test_verdict_only_can_resume_in_execution(self):
        self.row('a', 'good')
        self.row('b', 'reject:borrowed', 'reject[borrowed]')
        result = self.run_cli('--verdict-only', '--backend', 'checked-heap')
        self.assert_status(0, result)
        self.assertIn('2 verdicts: 1 accepted, 1 expected rejects, 0 failed', result.stdout)
        self.assertEqual(['batch good', 'batch reject:borrowed'], self.log.read_text().splitlines())
        self.assert_status(0, self.run_cli('--backend', 'checked-heap'))
        self.assertEqual(['batch good', 'batch reject:borrowed', 'test --internal-checked-heap good'],
                         self.log.read_text().splitlines())

    def test_partial_run_payload_is_not_a_pass(self):
        self.row('a', 'good')
        common = ('--receipts', self.receipts, '--backend', 'checked-heap')
        self.assert_status(0, self.run_cli(*common))
        for data, error in (
            ({}, 'incomplete'),
            (None, 'incomplete'),
            ({'representative': 'a', 'status': 'pass', 'log': 42}, 'invalid'),
            ({'representative': 'a', 'status': 'fail', 'log': None}, 'invalid'),
        ):
            with self.subTest(data=data):
                with sqlite3.connect(self.receipts / 'packed.sqlite3') as db:
                    db.execute("UPDATE receipt SET data = ? WHERE kind = 'run'", (json.dumps(data),))
                for attempt in (self.run_cli('merge'), self.run_cli(*common)):
                    self.assert_status(2, attempt)
                    self.assertIn(f'{error} run receipt', attempt.stderr)

    def test_changed_expectation_cannot_resume(self):
        self.row('a', 'good')
        common = ('--receipts', self.receipts, '--backend', 'checked-heap')
        self.assert_status(0, self.run_cli(*common))
        (self.rows / 'a/expect').write_text('reject why\nid=a\n')
        self.assert_status(2, self.run_cli(*common))

    def test_wrong_plan_database_refused(self):
        self.row('a', 'good')
        self.assert_status(0, self.run_cli('--receipts', self.receipts))
        plan = json.loads((self.receipts / 'plan.json').read_text())
        plan['timeout'] += 1
        with self.assertRaisesRegex(ValueError, 'different plan'):
            with packed.receipts(self.receipts / 'packed.sqlite3', plan):
                pass


class Protocol(unittest.TestCase):
    def test_wrapped_description(self):
        from run import materialize
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / 'probe.kova').write_text('// expect: accept a long\n// description\nimport std\n')
            work = materialize(root, root / 'work', lambda: False)
            self.assertEqual((work / 'probe/expect').read_text(), 'accept a long description\nprobe=probe\n')

    def test_batch_frame_requires_order_and_accepts_non_utf8_output(self):
        record = {'index': 0, 'status': 1, 'codes': ['syntax'], 'output': [255]}
        line = json.dumps(record) + '\n'
        self.assertEqual((1, {'syntax'}, '\ufffd'), batch_record(line.encode(), 0))
        for wrong in (line * 2, line.rstrip(), json.dumps(dict(record, index=1)) + '\n',
                      json.dumps(dict(record, status=False)) + '\n'):
            with self.subTest(wrong=wrong), self.assertRaises(ValueError):
                batch_record(wrong.encode(), 0)

    def test_invalid_reports_fail_every_label(self):
        label = 'src/row_0/p.test.kova "p"'
        out = f'pass  {label}\n1 test: 1 passed, 0 failed\n'
        err = ''
        for rc, stdout, stderr in (
            (1, out, err), (0, out, 'unexpected stderr\n'), (0, out.rsplit('1 test', 1)[0], err),
            (0, out.replace('row_0', 'unknown'), err), (0, out + f'pass  {label}\n', err),
            (0, out.replace('pass  ', 'FAIL  '), err), (None, out, err),
        ):
            self.assertNotEqual('pass', classify(rc, stdout, stderr, [label])[label])
        self.assertEqual({label: 'pass'}, classify(0, out, err, [label]))
        self.assertNotEqual('pass', run_result(0, '0 tests: 0 passed, 0 failed\n', ''))

    def test_blocked_pack_exit_status(self):
        passing = 'src/row_0/p.test.kova "p"'
        blocked = 'src/row_1/p.test.kova "p"'
        failing = 'src/row_2/p.test.kova "p"'
        err = f'src/row_1/p.test.kova:3:4: native test blocked in f: a shape\t{blocked}\n'
        passed = f'pass  {passing}\n'
        results = {passing: 'pass', blocked: 'native-blocked'}
        for expected_rc, out, expected in (
            (1, passed + f'FAIL  {failing}\n      exited with code 9\n2 tests: 1 passed, 1 failed\n',
             {**results, failing: 'fail'}),
            (125, passed + '1 test: 1 passed, 0 failed\n', results),
        ):
            labels = tuple(expected)
            for rc in (0, 1, 125):
                with self.subTest(expected_rc=expected_rc, rc=rc):
                    want = expected if rc == expected_rc else dict.fromkeys(labels, 'invalid-test-report')
                    self.assertEqual(want, classify(rc, out, err, labels))

    def test_standalone_guards(self):
        test = b'test "p" {\n    pass\n}\n'
        self.assertEqual(shape('a', 'accept', test), shape('b', 'accept', test))
        self.assertNotEqual(shape('a', 'accept', test), shape('a', 'accept', test + b'\n'))
        for expected, src in [('panic', test), ('accept', b'import elsewhere\n' + test),
                              ('accept', test + test), ('accept', None)]:
            self.assertIsNone(shape('a', expected, src).test)


if __name__ == '__main__':
    unittest.main()
