"""Exercise verification and relocation with tiny stand-ins, without a native toolchain."""
import json
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from bootstrap import seed


class Seed(unittest.TestCase):
    def setUp(self):
        base = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.work = base / 'work'
        self.work.mkdir()
        self.root = base / 'moved seed'

        def write(name, contents=b'fixture'):
            path = self.root / name
            path.parent.mkdir(exist_ok=True, parents=True)
            path.write_bytes(contents)

        for name in ('bin/kova', 'kit/include/kova_cread.h', 'kit/lib/libkova_cread.a', 'lib/std/kova.toml',
                     seed.ASSETS / 'std-written.pack', seed.MUSL / 'libc.a'):
            write(name)
        write(seed.ASSETS / 'std.inputs', bytes(64))
        write(seed.MUSL / 'runtime-dev.idx', b'KOVARIX\x03' + bytes(32))
        self.write_manifest(dict(host={'os': 'Linux', 'arch': 'x86_64', 'minimum_glibc': '2.34'},
                                 runtime_id='00' * 32, files=seed.inventory(self.root)))
        self.host = self.enterContext(patch.object(seed, 'host', return_value={'os': 'Linux', 'arch': 'x86_64'}))

    def write_manifest(self, manifest):
        path = self.root / 'manifest.json'
        path.write_text(json.dumps(manifest))
        self.pin = seed.digest(path)

    def launch(self):
        return seed.environment(self.root, self.pin, self.work)

    def test_move(self):
        with (patch.dict(os.environ, KOVA_TOOL_LINKER_DIR='', KOVA='other', KOVA_SELFHOST_CHECKER='other',
                         PATH='other', CC='other', KOVA_SELFHOST_RUNTIME_ID='other', C_INCLUDE_PATH='other'),
              patch('shutil.which', return_value='/usr/bin/ld.lld') as search):
            env = self.launch()
        search.assert_called_once_with('ld.lld', path='/usr/bin')
        self.assertNotIn('other', env.values())
        self.assertEqual(env['KOVA'], str(self.root / 'bin/kova'))
        self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '00' * 32)
        self.assertEqual(env['KOVA_SELFHOST_RUNTIME_BIN'], str(self.root / 'bin'))
        self.assertEqual(env['KOVA_SELFHOST_STD_PREFIX'], str(self.root / seed.ASSETS / 'std-prefix.image'))
        self.assertEqual(env['KOVA_SELFHOST_STD_SOURCE'], str(self.root / 'lib/std'))
        self.assertEqual((self.root / seed.ASSETS / 'std.inputs').read_bytes(), bytes(64))
        self.assertEqual(env['GIT_ALLOW_PROTOCOL'], 'none')
        self.assertEqual(env['CPATH'], f'{self.root}/kit/include')
        self.assertEqual(env['LIBRARY_PATH'], f'{self.root}/kit/lib')
        self.assertEqual(env['CC'], f'cc -L{self.work}/kit/lib')
        self.assertEqual((self.work / 'kit').resolve(), self.root / 'kit')
        self.assertEqual(env['PATH'], f'{self.work}:/usr/bin')
        self.assertEqual((self.work / 'ld').readlink(), Path('/usr/bin/ld.lld'))

    def test_system_linker_when_lld_is_absent(self):
        with patch.dict(os.environ, KOVA_TOOL_LINKER_DIR=''), patch('shutil.which', return_value=None):
            self.launch()
            self.assertFalse((self.work / 'ld').is_symlink())

    def test_missing(self):
        (self.root / 'kit/lib/libkova_cread.a').unlink()
        with self.assertRaisesRegex(ValueError, 'libkova_cread.a'):
            self.launch()

    def test_external_link_even_with_identical_bytes(self):
        path = self.root / 'kit/include/kova_cread.h'
        outside = path.rename(self.work / 'kova_cread.h')
        path.symlink_to(outside)
        with self.assertRaisesRegex(ValueError, 'symlink.*kova_cread.h'):
            self.launch()

    def test_corrupt(self):
        path = self.root / seed.ASSETS / 'std-written.pack'
        path.write_bytes(b'changed')
        with self.assertRaisesRegex(ValueError, 'std-written.pack'):
            self.launch()

    def test_corrupt_std_binding(self):
        path = self.root / seed.ASSETS / 'std.inputs'
        path.write_bytes(bytes(63) + b'\x01')
        with self.assertRaisesRegex(ValueError, 'std.inputs'):
            self.launch()

    def test_arm64_runtime_and_linker(self):
        manifest = json.loads((self.root / 'manifest.json').read_text())
        directory = self.root / seed.MUSL
        for system, arch, floor, current in [('Darwin', 'arm64', 'minimum_macos', dict(macos='15.1')),
                                             ('Linux', 'aarch64', 'minimum_glibc', {})]:
            directory = directory.rename(self.root / seed.RUNTIMES[arch])
            manifest.update(host={'os': system, 'arch': arch, floor: '15.0'}, files=seed.inventory(self.root))
            self.write_manifest(manifest)
            with (patch.object(seed, 'host', return_value=dict(os=system, arch=arch, **current)),
                  patch.dict(os.environ, KOVA_TOOL_LINKER_DIR=''),
                  patch.object(seed, 'linker', return_value=Path('/usr/bin/ld.lld')),
                  tempfile.TemporaryDirectory() as work):
                env = seed.environment(self.root, self.pin, Path(work))
                self.assertEqual((Path(work) / 'ld').is_symlink(), system == 'Linux')
                self.assertEqual(env['ZERO_AR_DATE'], '1')
                self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '00' * 32)

    def test_x86_abi(self):
        self.launch()
        self.host.assert_called_once_with(minimum=(2, 34))
        self.host.return_value['arch'] = 'aarch64'
        with self.assertRaisesRegex(ValueError, 'wrong seed host'):
            seed.verify(self.root, self.pin)

    def test_arm64_abi(self):
        manifest = json.loads((self.root / 'manifest.json').read_text())
        directory = self.root / seed.MUSL
        for system, arch, floor, host in [
                ('Linux', 'aarch64', dict(minimum_glibc='2.38'), dict(libc='glibc 2.39')),
                ('Darwin', 'arm64', dict(minimum_macos='15.0'), dict(macos='15.1'))]:
            directory = directory.rename(self.root / seed.RUNTIMES[arch])
            manifest.update(host=dict(os=system, arch=arch, **floor), files=seed.inventory(self.root))
            self.write_manifest(manifest)
            with patch.object(seed, 'host', return_value=dict(os=system, arch=arch, **host)) as current:
                seed.verify(self.root, self.pin)
                if system == 'Linux':
                    current.assert_called_once_with(minimum=(2, 38))
                    current.return_value['arch'] = 'x86_64'
                else:
                    current.return_value['macos'] = '14.9'
                with self.assertRaisesRegex(ValueError, 'wrong seed host'):
                    seed.verify(self.root, self.pin)

    def test_identity(self):
        path = self.root / 'manifest.json'
        manifest = json.loads(path.read_text())
        manifest['runtime_id'] = 'ff' * 32
        path.unlink()
        path.write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, 'manifest digest'):
            self.launch()
        self.pin = seed.digest(path)
        with self.assertRaisesRegex(ValueError, 'runtime identity'):
            self.launch()

    def test_stale(self):
        os.utime(self.root / seed.MUSL / 'libc.a', (2000000000, 2000000000))
        with self.assertRaisesRegex(ValueError, 'stale'):
            self.launch()
