"""Runtime C suite host and cross tool selection."""
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import runtime_conformance as suite


class RuntimeConformance(unittest.TestCase):
    def test_mac_host_uses_sdk_and_minimum_even_with_tsan(self):
        with (patch.object(suite.sys, 'platform', 'darwin'), patch.dict(os.environ, CC='cc -g'),
              patch('subprocess.check_output', return_value='/sdk\n')):
            for tsan in (False, True):
                tools = suite.runner('host', Path('out'), tsan)
                self.assertEqual(tools.cc, (['clang', '-fsanitize=thread', '-g'] if tsan else ['cc', '-g']) +
                                 [f'-mmacosx-version-min={suite.MACOS_MIN}', '-isysroot', '/sdk'])
                self.assertEqual(tools.prefix, [])
                self.assertIn(tools.heap, tools.inputs)

    def test_cross_build_or_missing_tool_is_not_native_execution(self):
        with (patch.object(suite.sys, 'platform', 'linux'), patch('platform.machine', return_value='x86_64'),
              patch('shutil.which', return_value=None), patch.dict(os.environ, SDKROOT='')):
            self.assertIn('no qemu', suite.runner('aarch64-linux-musl', Path('out'), False))
            self.assertIn('no macOS SDK', suite.runner('aarch64-macos', Path('out'), False))
            os.environ['SDKROOT'] = '/sdk'
            self.assertIsNone(suite.runner('aarch64-macos', Path('out'), False).prefix)

    def test_arm_needs_both_pinned_archives(self):
        for target in ('x86_64-linux-musl', 'aarch64-linux-musl'):
            with (self.subTest(target=target), TemporaryDirectory() as tmp,
                  patch.dict(suite.build_runtime.PINS, {target: 'bad'}),
                  self.assertRaisesRegex(SystemExit, f'wrong SHA-256: .*{target}')):
                suite.musl(Path(tmp), 'aarch64-linux-musl', [])
