"""Runtime C suite: host and cross tool selection, and its log."""
import io
import os
from pathlib import Path
import re
import subprocess
from tempfile import TemporaryDirectory
import threading
import unittest
from unittest.mock import patch

import runtime_conformance as suite


class RuntimeConformance(unittest.TestCase):
    def test_mac_host_uses_sdk_and_minimum_even_with_a_sanitizer(self):
        with (patch.object(suite.sys, 'platform', 'darwin'), patch.dict(os.environ, CC='cc -g'),
              patch('subprocess.check_output', return_value='/sdk\n')):
            for target, cc in {'host': ['cc', '-g'], **suite.SANITIZERS}.items():
                tools = suite.runner(target, Path('out'))
                self.assertEqual(tools.cc, cc +
                                 [f'-mmacosx-version-min={suite.MACOS_MIN}', '-isysroot', '/sdk'])
                self.assertEqual(tools.prefix, [])
                self.assertIn(tools.heap, tools.inputs)

    def test_cross_build_or_missing_tool_is_not_native_execution(self):
        with (patch.object(suite.sys, 'platform', 'linux'), patch('platform.machine', return_value='x86_64'),
              patch('shutil.which', return_value=None), patch.dict(os.environ, SDKROOT='')):
            self.assertIn('no qemu', suite.runner('aarch64-linux-musl', Path('out')))
            self.assertIn('no macOS SDK', suite.runner('aarch64-macos', Path('out')))
            os.environ['SDKROOT'] = '/sdk'
            self.assertIsNone(suite.runner('aarch64-macos', Path('out')).prefix)

    def test_ios_runs_in_a_simulator_and_only_links_for_a_device(self):
        with (patch.object(suite.sys, 'platform', 'darwin'), patch('subprocess.check_output', return_value='/sdk\n')):
            phone, simulator = (suite.runner(target, Path('out')) for target in suite.build_darwin.IOS)
        self.assertIsNone(phone.prefix)
        self.assertEqual(simulator.prefix, ['xcrun', 'simctl', 'spawn'])
        with patch.object(suite.sys, 'platform', 'linux'):
            self.assertIn('needs a Mac', suite.runner('aarch64-ios', Path('out')))

    def test_arm_needs_both_pinned_archives(self):
        for target in ('x86_64-linux-musl', 'aarch64-linux-musl'):
            with (self.subTest(target=target), TemporaryDirectory() as tmp,
                  patch.dict(suite.build_runtime.PINS, {target: 'bad'}),
                  self.assertRaisesRegex(SystemExit, f'wrong SHA-256: .*{target}')):
                suite.musl(Path(tmp), 'aarch64-linux-musl', [])

    def test_only_new_completed_os_tests_renew_the_watchdog(self):
        done = b'faults: 18 checks\n'
        with patch('subprocess.Popen') as start:
            child = start.return_value.__enter__.return_value
            child.communicate.side_effect = [subprocess.TimeoutExpired([], 120, output=out)
                                             for out in (done, done + b'still running\n')]
            with self.assertRaises(subprocess.TimeoutExpired):
                suite.run_suite([], suite.SUITE, '.', 120)
            self.assertEqual(child.communicate.call_count, 2)
            child.kill.assert_called_once()

    def test_only_the_main_thread_writes_the_log(self):
        # A build's output from another thread could land inside a verdict line.
        writers = set()

        class Log(io.StringIO):
            def write(self, text):
                writers.add(threading.current_thread())
                return super().write(text)

        def failed_link(argv, **_):
            return subprocess.CompletedProcess(argv, 1, '', 'ld: cannot find libclang_rt.tsan.a\n')

        with (patch('subprocess.run', failed_link), patch.object(suite.sys, 'platform', 'linux'),
              patch('sys.stdout', Log()) as log):
            self.assertEqual(suite.main(['host-tsan', 'host-asan']), 1)
        self.assertEqual(writers, {threading.main_thread()})
        self.assertIn('host-tsan dev: stress_test.c does not build\nld: cannot find', log.getvalue())
        self.assertIn('runtime conformance: 0 passed, 0 built only, 26 failed, 0 not run', log.getvalue())

    def test_the_absent_suite_leaves_a_system_none_of_its_subjects(self):
        text = suite.absent_prelude()
        for path in (suite.RUNTIME / 'os/absent').iterdir():
            self.assertEqual(re.findall(rf'"os/(\w+)/{path.name}"', text), ['absent'])

    def test_a_browser_that_is_missing_is_not_a_pass(self):
        with patch('shutil.which', return_value=None), patch('sys.stdout', io.StringIO()) as log:
            self.assertEqual(suite.main(['browser-wasm']), 0)
        self.assertIn('browser-wasm not run (no clang, no wasm-ld)', log.getvalue())
        self.assertIn('runtime conformance: 0 passed, 0 built only, 0 failed, 39 not run', log.getvalue())

    def test_an_unknown_target_names_the_known_ones(self):
        with self.assertRaisesRegex(SystemExit, 'unsupported runtime target: --tsan .*host-tsan'):
            suite.main(['--tsan'])
