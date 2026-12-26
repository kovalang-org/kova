"""The portable Windows install must agree with the native distribution writer."""
import errno
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch

import verify_switch
import windows_compiler as windows
from windows_target import TARGETS, native


def executable(machine):
    return bytes(60) + b'\x40\0\0\0PE\0\0' + machine.to_bytes(2, 'little')


class WindowsInstall(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.binary = self.root / 'kova.exe'
        self.binary.write_bytes(executable(0xaa64))
        self.assets = self.root / 'kova-runtime'
        for name in ('lib/std/Z', 'lib/std/a/z', 'lib/std/a.b', 'docs/guide.md', 'lib/runtime/é.h',
                     'kova-runtime/include/a.h', 'kova-runtime/Z/a', 'kova-runtime/a/b', 'kova-runtime/a.c'):
            path = self.root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(b'one\r\ntwo\n')
        archives = windows.manifest(self.assets)
        for name in (*verify_switch.STD_ASSETS, 'commit'):
            (self.assets / name).write_bytes(name.encode())
        windows.snapshot(self.assets, windows.sources(self.root), verify_switch.driver_id(self.binary), b'r' * 32, archives)

    def test_portable_bytes(self):
        snap = self.assets / 'snapshot'
        inputs = verify_switch.std_inputs(self.root)
        record = b'r' * 32 + verify_switch.std_objects.std_digest(b'r' * 32, inputs['lib/std'])
        verify_switch.verify_snapshot(self.assets, snap, inputs, record)
        names = ('driver', 'sources', 'runtime', 'headers', 'seal')
        written = {name: (snap / name).read_bytes() for name in names}
        for name in names:
            (snap / name).unlink()
        verify_switch.bind_driver(self.binary, self.assets)
        verify_switch.pin_files(self.assets, snap, inputs, distribution=True)
        self.assertEqual(written, {name: (snap / name).read_bytes() for name in names})
        (self.root / 'lib/std/Z').chmod(0o755)
        self.assertEqual(inputs, windows.sources(self.root))
        (self.root / 'lib/std/link').symlink_to('Z')
        with self.assertRaisesRegex(ValueError, 'link'):
            windows.sources(self.root)

    def test_native_compiler_processor(self):
        for machine, pe in [('AMD64', 0x8664), ('ARM64', 0xaa64)]:
            with patch('platform.machine', return_value=machine):
                self.binary.write_bytes(executable(pe))
                native().check_compiler(self.binary)
        with patch('platform.machine', return_value='unknown'), self.assertRaisesRegex(ValueError, 'processor: unknown'):
            native()

    def test_compiler_processor_must_match_even_where_emulation_is_available(self):
        arm = TARGETS['windows-arm64']
        for machine, error in [(0x8664, 'windows-x86_64'), (0x1234, '0x1234')]:
            self.binary.write_bytes(executable(machine))
            with self.assertRaisesRegex(ValueError, f'{error}.*windows-arm64'):
                arm.check_compiler(self.binary)

    def test_three_builds_and_whole_tree_comparison(self):
        arm = TARGETS['windows-arm64']

        def copy(out, driver, *, target):
            self.assertIs(target, arm)
            out.mkdir()
            shutil.copytree(driver.parent / 'kova-runtime', out / 'kova-runtime')
            return shutil.copyfile(driver, out / 'kova.exe')

        with patch.object(windows, 'build', side_effect=copy) as build:
            windows.bootstrap(self.root, self.binary, arm)
            self.assertEqual([c.args[1] for c in build.call_args_list],
                             [self.binary, self.root / 'A/kova.exe', self.root / 'B/kova.exe'])
        for name, data in [('kova.exe', b'other'), ('kova.exe', b''), ('kova-runtime/a/b', b''),
                           ('kova-runtime/snapshot/headers', None), ('kova-runtime/snapshot/lib/std/Z', None),
                           ('kova-runtime/extra', b'extra')]:
            path = self.root / 'C' / name
            with self.subTest(name=name, data=data), patch.object(windows, 'build', lambda out, driver, target: out / 'kova.exe'):
                if data is None:
                    path.unlink()
                else:
                    path.write_bytes(data)
                with self.assertRaises(ValueError):
                    windows.bootstrap(self.root, self.binary, arm)
                shutil.rmtree(self.root / 'C')
                copy(self.root / 'C', self.binary, target=arm)

    def test_failed_install_is_not_published(self):
        out = self.root / 'new'
        with patch.object(windows.llvm_mingw, 'programs', return_value=self.root), \
                patch.object(windows.subprocess, 'run'), patch.object(windows, 'Linker'), \
                patch.object(windows, 'install', side_effect=OSError(errno.ENOSPC, 'disk full')):
            for _ in range(2):
                with self.assertRaisesRegex(OSError, 'disk full'):
                    windows.build(out, self.binary)
                self.assertFalse(out.exists())
