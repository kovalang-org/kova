"""Exercise capture and relocation with tiny stand-ins, without a native toolchain."""
import io
import json
import os
from pathlib import Path
import tarfile
import tempfile
import unittest
from unittest.mock import patch

from bootstrap import seed


class Seed(unittest.TestCase):
    def setUp(self):
        base = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.work = base / 'work'
        self.work.mkdir()
        proof = base / 'proof'
        source = 'a' * 40

        def write(name, contents=b'fixture'):
            path = proof / name
            path.parent.mkdir(exist_ok=True, parents=True)
            path.write_bytes(contents)
            return path

        compiler = write('dev/bin/kova')
        compiler.with_name('kova-runtime').symlink_to(base / 'gone')
        write('self/bin/kova')
        write('compiler.txt', f'compiler: gone sha256={seed.digest(compiler)} source={source}'.encode())
        write('reader/kova_cread.h')
        write('reader/libkova_cread.a')
        self.enterContext(patch.object(seed, 'reader', return_value=proof / 'reader'))
        for name in seed.runtime_files():
            write('reference' / seed.ASSETS / name)
        write('reference' / seed.ASSETS / 'commit', source.encode())
        write('reference' / seed.ASSETS / 'std.inputs', bytes(64))
        write('reference' / seed.MUSL / 'runtime-dev.idx', b'KOVARIX\x03' + bytes(32))
        data = io.BytesIO()
        with tarfile.open(fileobj=data, mode='w') as tar:
            for name in ['docs/cli.md', 'lib/std/kova.toml', 'lib/runtime/a']:
                tar.addfile(tarfile.TarInfo(name))
        self.enterContext(patch.object(seed, 'host', return_value={'os': 'Linux', 'arch': 'x86_64'}))
        self.enterContext(patch.object(seed, 'tools', return_value={}))
        original = base / 'original'
        with patch.object(seed.subprocess, 'check_output', side_effect=['b' * 40, data.getvalue()]):
            self.pin = seed.capture(proof, original)
        self.root = original.rename(base / 'moved seed')
        for directory in [self.root, *self.root.rglob('*')]:
            if directory.is_dir():
                directory.chmod(0o755)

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
        self.assertFalse((self.root / 'kit/kstash').exists())
        self.assertEqual(env['CPATH'], f'{self.root}/kit/include')
        self.assertEqual(env['LIBRARY_PATH'], f'{self.root}/kit/lib')
        self.assertEqual(env['CC'], f'cc -L{self.work}/kit/lib')
        self.assertEqual((self.work / 'kit').resolve(), self.root / 'kit')
        self.assertEqual(env['PATH'], f'{self.work}:/usr/bin')
        self.assertEqual((self.work / 'ld').readlink(), Path('/usr/bin/ld.lld'))

    def test_run_is_offline_even_outside_the_source_root(self):
        source = self.work / 'source'
        # TMPDIR can be inside a checkout. Expose only the fixture's compiler manifest.
        is_file = Path.is_file

        def fixture_file(path):
            if path.match('compiler/kova.toml'):
                return path == source / 'compiler/kova.toml'
            return is_file(path)

        self.enterContext(patch.object(Path, 'is_file', fixture_file))
        for cwd in (self.work, source / 'compiler/cmd/kova'):
            with (self.subTest(cwd=cwd), patch('sys.argv', ['seed.py', 'run', str(self.root), self.pin, 'doc', '.']),
                  patch.object(Path, 'cwd', return_value=cwd), patch('subprocess.call') as call,
                  patch.object(seed, 'compiler_deps') as stage):
                seed.main()
                env = call.call_args.kwargs['env']
                self.assertEqual(env['GIT_ALLOW_PROTOCOL'], 'none')
                if cwd == self.work:
                    stage.assert_not_called()
                else:
                    stage.assert_called_once_with(source, env)

    def test_system_linker_when_lld_is_absent(self):
        manifest = self.root / 'manifest.json'
        data = json.loads(manifest.read_text())
        data['tools']['ld.lld'] = 'LLD'
        manifest.unlink()
        manifest.write_text(json.dumps(data))
        self.pin = seed.digest(manifest)
        with patch.dict(os.environ, KOVA_TOOL_LINKER_DIR=''), patch('shutil.which', return_value=None):
            self.launch()
            self.assertFalse((self.work / 'ld').is_symlink())
        with patch.object(seed, 'tools', return_value={'ld.lld': 'wrong'}), self.assertRaisesRegex(ValueError, 'tools'):
            seed.verify(self.root, self.pin)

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
        path.unlink()
        path.write_bytes(b'changed')
        path.chmod(0o444)
        with self.assertRaisesRegex(ValueError, 'std-written.pack'):
            self.launch()

    def test_corrupt_std_binding(self):
        path = self.root / seed.ASSETS / 'std.inputs'
        path.unlink()
        path.write_bytes(bytes(63) + b'\x01')
        path.chmod(0o444)
        with self.assertRaisesRegex(ValueError, 'std.inputs'):
            self.launch()

    def test_arm64_runtime_and_linker(self):
        path = self.root / 'manifest.json'
        manifest = json.loads(path.read_text())
        directory = self.root / seed.MUSL
        for system, arch, runtime, ld in [('Darwin', 'arm64', 'aarch64-macos', 'ld'),
                                          ('Linux', 'aarch64', 'aarch64-linux-musl', 'ld'),
                                          ('Linux', 'aarch64', 'aarch64-linux-musl', 'ld.lld')]:
            directory = directory.rename(self.root / seed.ASSETS / runtime)
            manifest.update(host={'os': system, 'arch': arch}, tools={ld: 'version'}, files=seed.inventory(self.root))
            path.unlink()
            path.write_text(json.dumps(manifest))
            self.pin = seed.digest(path)
            with (patch.object(seed, 'host', return_value=manifest['host']),
                  patch.object(seed, 'tools', return_value=manifest['tools']) as tools,
                  patch.dict(os.environ, KOVA_TOOL_LINKER_DIR=''),
                  patch.object(seed, 'linker', return_value=Path('/usr/bin/ld.lld')),
                  tempfile.TemporaryDirectory() as work):
                env = seed.environment(self.root, self.pin, Path(work))
                tools.assert_called_once_with(system_ld=ld == 'ld')
                self.assertEqual((Path(work) / 'ld').is_symlink(), ld == 'ld.lld')
                self.assertEqual(env['ZERO_AR_DATE'], '1')
                self.assertEqual(env['KOVA_SELFHOST_RUNTIME_ID'], '00' * 32)

    def test_portable_abi_does_not_relax_local_tool_pins(self):
        path = self.root / 'manifest.json'
        manifest = json.loads(path.read_text())
        manifest['host']['minimum_glibc'] = '2.34'
        manifest['tools'] = {'cc': 'original SDK'}
        path.unlink()
        path.write_text(json.dumps(manifest))
        self.pin = seed.digest(path)
        with patch.object(seed, 'host', return_value={'os': 'Linux', 'arch': 'x86_64'}) as host:
            self.launch()
            host.assert_called_once_with(minimum=(2, 34))
        with patch.object(seed, 'host', return_value={'os': 'Linux', 'arch': 'aarch64'}):
            with self.assertRaisesRegex(ValueError, 'wrong seed host'):
                seed.verify(self.root, self.pin)

    def test_portable_arm64_abi(self):
        path = self.root / 'manifest.json'
        manifest = json.loads(path.read_text())
        directory = self.root / seed.MUSL
        for system, arch, floor, host in [
                ('Linux', 'aarch64', dict(minimum_glibc='2.38'), dict(libc='glibc 2.39')),
                ('Darwin', 'arm64', dict(minimum_macos='15.0'), dict(macos='15.1'))]:
            directory = directory.rename(self.root / seed.RUNTIMES[arch])
            manifest.update(host=dict(os=system, arch=arch, **floor), files=seed.inventory(self.root))
            path.unlink()
            path.write_text(json.dumps(manifest))
            pin = seed.digest(path)
            with patch.object(seed, 'host', return_value=dict(os=system, arch=arch, **host)) as current:
                seed.verify(self.root, pin)
                if system == 'Linux':
                    current.assert_called_once_with(minimum=(2, 38))
                    current.return_value['arch'] = 'x86_64'
                else:
                    current.return_value['macos'] = '14.9'
                with self.assertRaisesRegex(ValueError, 'wrong seed host'):
                    seed.verify(self.root, pin)

    def test_wrong_host(self):
        with patch.object(seed, 'host', return_value={'arch': 'aarch64'}), self.assertRaisesRegex(ValueError, 'host'):
            self.launch()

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
