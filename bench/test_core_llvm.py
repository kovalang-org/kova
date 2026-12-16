import contextlib
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import core_llvm


class Scoreboard(unittest.TestCase):
    def test_repeat_reverses_only_the_timed_pair(self):
        for close in (True, False):
            calls = []

            def sample(out, action, lane, binary, launcher, tag, timed):
                calls.append((lane, timed))
                # zoo_batch does more work in the faster lane, so raw CPU time is not the ratio.
                if lane == 'llvm-o2-release':
                    return dict(lane=lane, cpu_us=2000, work=200)
                return dict(lane=lane, cpu_us={'0': 1050, '1': 1010}.get(tag, 0) if close else 1200, work=100)

            with tempfile.TemporaryDirectory() as temp, patch.object(core_llvm, 'sample_scoreboard', sample):
                lanes = dict.fromkeys(core_llvm.RELEASE_LANES)
                result = core_llvm.scoreboard_row(Path(temp) / 'row', dict(kind='lox', benchmark='zoo_batch'),
                                                 lanes, None, 1)
            first = [('llvm-o2-release', False), ('native', False), ('llvm-o2-release', True), ('native', True)]
            self.assertEqual(calls, first + ([('native', True), ('llvm-o2-release', True)] if close else []))
            self.assertAlmostEqual(result['ratio'], 1.03 if close else 1.20)

    def test_report_weights_programs_not_inputs_and_names_build_failure(self):
        data = dict(host={'cpu': 'Example CPU', 'target': 'macos-arm64'}, git='0' * 40, load_start=[2],
                    load_end=[1], build_failures={'missing': {'llvm-o2-release': 'link failed'}}, inputs={},
                    programs={'a': dict(inputs=3, ratio=1), 'b': dict(inputs=1, ratio=1.44)})
        with tempfile.TemporaryDirectory() as temp, contextlib.redirect_stdout(io.StringIO()) as output:
            self.assertEqual(core_llvm.scoreboard_report(Path(temp), data), 0)
        text = output.getvalue()
        self.assertTrue(text.startswith('same graph through Clang -O2: geomean 1.200× (2 programs, 4 inputs); '
                                        'worst b 1.44×\n'))
        self.assertIn('Excluded missing (llvm-o2-release build): link failed', text)

    def test_output_mismatch_and_crash_exclude_the_entire_program(self):
        groups = {'a': ['a/first', 'a/second'], 'b': ['b-main'], 'broken': ['broken/ok', 'broken/bad', 'broken/crash']}
        actions = {key: dict(kind='checksum', expected='ok\n', work=1, argv=[key])
                   for keys in groups.values() for key in keys}
        lanes = {lane: {'exe': lane} for lane in core_llvm.RELEASE_LANES}
        plan = dict(launcher=None, actions=actions, build_failures={}, git='0' * 40, kova='0' * 64,
                    packages={name: dict(keys=keys, lanes=lanes) for name, keys in groups.items()})

        def run(argv, cwd, env):
            lane, key = argv
            native = lane == 'native'
            cpu = 100 * ({'a/first': 1, 'a/second': 4, 'b-main': 8}.get(key, 16) if native else 1)
            return dict(status=-11 if native and key == 'broken/crash' else 0, stderr='', cpu_us=cpu,
                        stdout=b'wrong\n' if not native and key == 'broken/bad' else b'ok\n')

        with tempfile.TemporaryDirectory() as temp, contextlib.redirect_stdout(io.StringIO()) as output, \
                contextlib.redirect_stderr(io.StringIO()), patch.object(core_llvm.targets, 'run', run), \
                patch.object(core_llvm.targets, 'build_launcher'), patch.object(core_llvm.targets, 'load', return_value=[1]), \
                patch.object(core_llvm.targets, 'host_info', return_value=dict(cpu='CPU', target='macos-arm64')):
            out = Path(temp)
            core_llvm.bench.save(out / 'prepare.json', plan)
            data = core_llvm.measure_scoreboard(out)
            self.assertEqual({name: p['inputs'] for name, p in data['programs'].items()}, {'a': 2, 'b': 1})
            self.assertEqual(core_llvm.scoreboard_report(out, data), 1)
        text = output.getvalue()
        self.assertTrue(text.startswith('same graph through Clang -O2: geomean 4.000× (2 programs, 3 inputs); '
                                        'worst b 8.00×\n'))
        self.assertIn('Excluded broken (input broken/bad): llvm-o2-release:', text)
        self.assertIn('output failed checksum oracle', text)
        self.assertIn('Excluded broken (input broken/crash): native: exit -11', text)

    def test_missing_toolchain_leaves_no_paired_programs(self):
        def build(out, source, name, kova, *, oracle, release):
            if oracle:
                raise FileNotFoundError('clang not found')
            return {'exe': 'native'}

        with tempfile.TemporaryDirectory() as temp, contextlib.redirect_stdout(io.StringIO()) as output, \
                contextlib.redirect_stderr(io.StringIO()), patch.object(core_llvm, 'core_binary', build), \
                patch.object(core_llvm.inputs, 'packages', return_value=[(Path(temp), 'a', ['a-main'])]), \
                patch.object(core_llvm.inputs, 'open_frozen'), \
                patch.object(core_llvm.inputs, 'build_launcher', return_value=dict(exe='launcher')), \
                patch.object(core_llvm.targets, 'build_launcher'), \
                patch.object(core_llvm.targets, 'host_info', return_value=dict(cpu='CPU', target='linux-x86_64')):
            out = Path(temp) / 'run'
            core_llvm.prepare_scoreboard(out, Path(sys.executable))
            data = core_llvm.measure_scoreboard(out)
            self.assertEqual(core_llvm.scoreboard_report(out, data), 1)
        self.assertIn('no geomean', output.getvalue())
        self.assertIn('Excluded a (llvm-o2-release build): clang not found', output.getvalue())

    def test_empty_inputs_stop_before_preparation(self):
        with tempfile.TemporaryDirectory() as temp, \
                patch.object(core_llvm.inputs, 'packages', return_value=[(Path(temp), 'empty', [])]), \
                patch.object(core_llvm.inputs, 'open_frozen') as prepare:
            out = Path(temp) / 'run'
            with self.assertRaisesRegex(ValueError, 'empty: no scoreboard inputs'):
                core_llvm.prepare_scoreboard(out, Path(sys.executable))
            prepare.assert_not_called()
            self.assertFalse(out.exists())

    def test_remote_failure_leaves_no_receipt_or_summary(self):
        with tempfile.TemporaryDirectory() as temp, contextlib.redirect_stdout(io.StringIO()) as output, \
                patch.dict(core_llvm.os.environ, KOVA_REMOTE_HOST='test-host'):
            remote = Path(temp) / 'remote.py'
            remote.write_text('print(\'{"inputs":\', flush=True)\nraise SystemExit(255)\n')
            out = Path(temp) / 'run'
            with patch.object(core_llvm.targets, 'REMOTE', remote), \
                    self.assertRaisesRegex(SystemExit, 'the run on test-host exited 255'):
                core_llvm.macos(out, 'HEAD', None, None, (), scoreboard=True)
            self.assertFalse((out / 'receipt.json').exists())
            self.assertFalse((out / 'REPORT.md').exists())
        self.assertEqual(output.getvalue(), '')


if __name__ == '__main__':
    unittest.main()
