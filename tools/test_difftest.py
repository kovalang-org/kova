"""Checks for the differential harness; run with python3 -B tools/test_difftest.py."""

import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import difftest
import difftest_memory
from difftest import (FILE, HEADER, LANES, SUMMARY, Run, difference,
                      load_expected, oracle_ok,
                      program, recorded_run, RECORDED, source_sha256)


def run(digest=10, reason='integer overflow', line=3, stderr='', status=1, trace=''):
    return Run(status, f'{HEADER}\n      digest {digest}\n'
               f'      panic: {reason} at {FILE}:{line}:5\n{trace}{SUMMARY}\n', stderr, False)


class DifferentialTest(unittest.TestCase):
    def test_source_is_independent_of_python_hash_seed(self):
        def generate(hash_seed):
            return subprocess.check_output(
                [sys.executable, '-B', '-c',
                 'from difftest import program; print([program(i) for i in range(128)])'],
                cwd=Path(__file__).resolve().parent, env=dict(os.environ, PYTHONHASHSEED=hash_seed))

        self.assertEqual(generate('1'), generate('2'))

    def test_a_target_runs_the_records_through_its_runner(self):
        records = load_expected(RECORDED)
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp:
            for target, narrow in (('linux-arm64', False), ('browser-wasm', True)):
                calls = []

                def launch(_kova, _pkg, flags, env, source):
                    calls.append((flags, env['KOVA_INTERNAL_RUNNER'], source))
                    return recorded_run(records[8])

                argv = ['difftest.py', sys.executable, '--seeds=8..8', f'--target={target}', f'--output={tmp}']
                with patch.object(sys, 'argv', argv), patch.object(difftest, 'run', launch), \
                        patch.object(difftest, 'no_core_dumps'), patch('builtins.print'), patch.dict(os.environ), \
                        patch.object(difftest.target_cases, 'run_env', return_value={'KOVA_INTERNAL_RUNNER': 'the runner'}):
                    os.environ.pop('KOVA_INTERNAL_RUNNER', None)
                    self.assertEqual(difftest.main(), 0)
                self.assertEqual(calls, [((f'--target={target}', *flags), 'the runner',
                                          program(8, narrow)[0]) for flags in LANES.values()])

    def test_where_size_types_are_narrow_the_same_values_convert_at_64_bits(self):
        for seed in range(128):
            wide, narrow = program(seed), program(seed, narrow=True)
            self.assertEqual(wide[1], narrow[1])
            for a, b in zip(wide[0].splitlines(), narrow[0].splitlines(), strict=True):
                if a != b:
                    self.assertEqual(a.replace('usize', 'u64').replace('isize', 'i64'), b)

    def test_native_tier_flags(self):
        self.assertEqual({'fast': (), 'optimised': ('--release',)}, LANES)

    def test_recorded_results_cover_the_landing_range_of_this_generator(self):
        records = load_expected(RECORDED)
        self.assertEqual(list(range(128)), sorted(records))
        for seed, record in records.items():
            self.assertEqual(source_sha256(program(seed)[0]), record['source_sha256'], f'seed {seed}')

    def test_recorded_results(self):
        record = {'seed': 5, 'digest': 'digest 77', 'panic': 'digest complete', 'site': [9, 5]}
        report = run(digest=77, reason='digest complete', line=9, trace=f'        in f {FILE}:1:1\n')
        want = recorded_run(record)
        self.assertEqual(report.transcript(), want.transcript())
        self.assertEqual('', difference(want, run(digest=77, reason='digest complete', line=9,
                                                  stderr='')))
        self.assertEqual('digest', difference(want, run(digest=78, reason='digest complete', line=9,
                                                        stderr='')))
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp:
            path = Path(tmp) / 'expected.jsonl'
            path.write_text(json.dumps(record) + '\n')
            self.assertEqual({5: record}, load_expected(path))
            # JSON booleans and floats can compare equal to integer keys.
            for seed in (False, 5.0):
                path.write_text(json.dumps(dict(record, seed=seed)))
                with self.assertRaisesRegex(ValueError, 'invalid seed'):
                    load_expected(path)
            path.write_text((json.dumps(record) + '\n') * 2)
            with self.assertRaises(ValueError):
                load_expected(path)

    def test_replay_is_ignored_only_immediately_before_summary(self):
        frame = f'        in f {FILE}:1:1\n'
        replay = f"    replay: /path/to/kova test --name='differential' {FILE}\n"
        self.assertEqual('', difference(run(), run(trace=frame + replay)))
        self.assertEqual('', difference(run(), run(trace='      more context\n' + replay)))
        for tail in (replay + replay, replay + frame, frame + '    replay: \n',
                     frame + ' ' + replay, 'unexpected\n' + replay):
            with self.subTest(tail=tail):
                self.assertEqual('stdout shape', difference(run(), run(trace=tail)))

    def test_missing_or_stale_record_stops_before_launch(self):
        for fixture in ('', json.dumps({'seed': 0, 'source_sha256': 'stale'}) + '\n'):
            with self.subTest(fixture=fixture), tempfile.TemporaryDirectory(dir='/var/tmp') as tmp:
                path = Path(tmp)
                expected = path / 'expected.jsonl'
                expected.write_text(fixture)
                argv = ['difftest.py', sys.executable, '--seeds=0..0', f'--output={path}', f'--expected={expected}']
                with patch.object(sys, 'argv', argv), patch.object(difftest, 'run') as launch, \
                        patch.object(difftest, 'no_core_dumps'), patch('builtins.print'):
                    self.assertEqual(1, difftest.main())
                    launch.assert_not_called()
                self.assertIn('no recorded result for this source', next(path.glob('*/failure.txt')).read_text())

    def test_verified_sweep_compares_both_commands_to_read_only_records(self):
        records = load_expected(RECORDED)
        binary = Path(sys.executable).resolve()
        verify = '--internal-verify-lowered'
        commands = [[binary, 'test', verify, FILE], [binary, 'test', verify, '--release', FILE]]
        for corrupt in (None, 'digest', 'seed'):
            with self.subTest(corrupt=corrupt), tempfile.TemporaryDirectory(dir='/var/tmp') as tmp:
                expected = Path(tmp) / 'expected.jsonl'
                fixture = records.copy()
                if corrupt:
                    fixture[0] = dict(records[0], **{corrupt: 'digest 0' if corrupt == 'digest' else 128})
                text = ''.join(json.dumps(row) + '\n' for row in fixture.values())
                expected.write_text(text)
                argv = ['difftest.py', sys.executable, '--verify-lowered', '--seeds=0..127',
                        f'--expected={expected}', f'--output={tmp}']
                with patch.object(sys, 'argv', argv), patch.object(subprocess, 'Popen') as launch, \
                        patch.object(difftest, 'signal_group'), patch.object(difftest, 'no_core_dumps'), \
                        patch('builtins.print'):
                    child = launch.return_value
                    child.returncode = 1
                    child.communicate.side_effect = [(recorded_run(records[i]).stdout.encode(), b'')
                                                     for i in range(128) for _ in commands]
                    self.assertEqual(difftest.main(), 1 if corrupt else 0)
                self.assertEqual(expected.read_text(), text)
                count = {None: 128, 'digest': 1, 'seed': 0}[corrupt]
                self.assertEqual([c.args[0] for c in launch.call_args_list], commands * count)

    def test_compares_each_native_tier_to_the_record(self):
        want = recorded_run(load_expected(RECORDED)[0])
        for mismatch in ('fast', 'optimised'):
            with self.subTest(lane=mismatch), tempfile.TemporaryDirectory(dir='/var/tmp') as tmp:
                def launch(_kova, _pkg, flags, _env, _source):
                    out = want.stdout if flags != LANES[mismatch] else want.stdout.replace(want.transcript()[0], '      digest 0')
                    return Run(1, out, '', False)

                argv = ['difftest.py', sys.executable, '--seeds=0..0', f'--output={tmp}']
                with patch.object(sys, 'argv', argv), patch.object(difftest, 'run', side_effect=launch) as test, \
                        patch.object(difftest, 'no_core_dumps'), patch('builtins.print'):
                    self.assertEqual(1, difftest.main())
                    self.assertEqual([(), ('--release',)], [c.args[2] for c in test.call_args_list])
                self.assertIn(f'{mismatch}: digest', next(Path(tmp).glob('*/failure.txt')).read_text())

    def test_native_checks_status_and_stderr_even_with_identical_stdout(self):
        self.assertEqual('', difference(run(), run()))
        self.assertIn('unexpected stderr', difference(run(), run(stderr='broken child\n')))
        self.assertIn('unsupported', difference(run(), run(
            status=125, stderr='digest.test.kova:8:6: native test blocked in fold: missing shape\t'
                               'digest.test.kova "differential"\n')))

    def test_first_panic_and_status_are_observable(self):
        oracle = run(trace=f'        in checked {FILE}:7:9\n')
        self.assertEqual('', difference(oracle, run(stderr='')))
        self.assertEqual('digest', difference(oracle, run(digest=20, stderr='')))
        self.assertEqual('panic site', difference(oracle, run(line=4, stderr='')))
        self.assertEqual('status -11', difference(oracle, run(stderr='', status=-11)))
        self.assertFalse(oracle_ok(run(status=0), 'integer overflow'))
        self.assertFalse(oracle_ok(run(reason='index 0 is out of range for a length of 0'), 'index '))


class MemoryPrograms(unittest.TestCase):
    def test_both_tiers_must_produce_a_digest_and_reach_the_final_panic(self):
        good = run(reason='digest complete')
        for bad in (Run(1, '', '', False), Run(1, 'error[unused]: x', '', False),
                    run(status=None), run(status=-11), run(reason='overflow')):
            for results in ([bad, bad], [good, bad]):
                with self.subTest(results=results), patch.object(difftest, 'run', side_effect=results):
                    self.assertTrue(difftest.tiers(None, None, (), {}, '')[0])

    def test_no_programs_cannot_pass(self):
        argv = ['difftest.py', sys.executable, '--seeds=none']
        with patch('sys.stderr'), patch.object(difftest, 'no_core_dumps'):
            for extra in ([], ['--fresh=-1'], ['--fresh=0', '--minutes=0'], ['--fresh=0', '--minutes=nan']):
                with patch.object(sys, 'argv', argv + extra), self.assertRaises(SystemExit) as error:
                    difftest.main()
                self.assertNotEqual(error.exception.code, 0)
            with patch.object(sys, 'argv', argv + ['--fresh=0', '--minutes=1e-30']), patch('builtins.print'):
                self.assertEqual(difftest.main(), 1)

    def test_a_group_alone_does_what_it_does_among_the_others(self):
        whole = difftest_memory.program(difftest.Random, 4)
        for n in range(difftest_memory.GROUPS):
            alone = difftest_memory.program(difftest.Random, 4, [n])
            self.assertIn(alone[alone.index('struct S'):alone.index('test "differential"')].strip(), whole)

    def test_sizes_stand_on_both_sides_of_the_compilers_limits(self):
        sizes = {t.bytes() for n in range(600) for _, t in difftest_memory.Group(difftest.Random(n), n).parts}
        for limit in (16, 64, 128):
            self.assertLessEqual({limit - 8, limit, limit + 8}, sizes)

    def test_pointers_reach_only_whole_words_of_fields_inside_their_array(self):
        raw = 0
        for n in range(1200):
            g = difftest_memory.Group(difftest.Random(n), 0)
            text = g.text()
            if 'ptr::' not in text:
                continue
            raw += 1
            self.assertEqual(g.inner.bytes(), sum(f.bytes() for f in g.inner.fields))
            words, rest = divmod(g.inner.bytes(), 8)
            self.assertEqual(rest, 0)
            for at, moved in re.findall(r'at0\(mut [wl], (\d+)( \+ k)?\)', text):
                self.assertLessEqual(int(at) + (3 if moved else 0) + words, g.span)
            self.assertLessEqual(3 + words, g.span)  # `k` alone
        self.assertGreater(raw, 400)

    def test_what_a_cut_left_unused_goes_too(self):
        source = 'import std::ptr\nfn gone(n: u64) u64 {\n    return n\n}\nfn f(n: u64) u64 {\n    var a = n\n    return a\n}\n'
        log = ('digest.test.kova:1:8: error[unused-import]: x\ndigest.test.kova:2:4: warning[unused-function]: x\n'
               'digest.test.kova:6:9: error[unchanged-var]: x\n')
        self.assertEqual(difftest_memory.tidy(source, log), 'fn f(n: u64) u64 {\n    let a = n\n    return a\n}\n')
        self.assertIsNone(difftest_memory.tidy(source, ''))

    def test_reduces_to_the_lines_that_matter(self):
        source = 'a\nif x {\n    b\n    wrong\n}\nfor y {\n    c\n}\n'
        self.assertEqual(difftest_memory.reduce(source, lambda text: text if 'wrong' in text else None), '    wrong\n')

    def test_a_mismatch_prints_its_seed_the_program_and_one_command(self):
        def launch(_kova, _pkg, flags, _env, source):
            digest = 2 if '--release' in flags and 'go3(' in source else 1
            return Run(1, f'{HEADER}\n      digest {digest}\n      panic: digest complete at {FILE}:3:5\n{SUMMARY}\n', '', False)

        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp:
            argv = ['difftest.py', sys.executable, '--seeds=none', '--fresh=9000000', '--jobs=1', f'--output={tmp}']
            with patch.object(sys, 'argv', argv), patch.object(difftest, 'run', launch), \
                    patch.object(difftest, 'no_core_dumps'), patch('builtins.print') as shown:
                self.assertEqual(difftest.main(), 1)
            text = '\n'.join(str(call.args[0]) for call in shown.call_args_list)
            self.assertIn('go3(', text)
            self.assertNotIn('go2(', text)
            self.assertIn('--seeds=none --memory=9000000..9000000', text)
            self.assertEqual(len(os.listdir(tmp)), 1)


if __name__ == '__main__':
    unittest.main()
