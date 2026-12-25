"""Checks for the differential harness; run with python3 -B tools/test_difftest.py."""

import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import difftest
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
                        patch.object(difftest, 'no_core_dumps'), patch('builtins.print'):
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


if __name__ == '__main__':
    unittest.main()
