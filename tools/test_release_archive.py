from pathlib import Path
import platform
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from macos_target import MACOS_MIN, read_minimum
from release import archive, linux_floor


@unittest.skipUnless(platform.system() == 'Linux' and platform.machine() in linux_floor.LOADERS, 'Linux ELF')
class LinuxFloor(unittest.TestCase):
    @patch('os.confstr', return_value='glibc 2.34')
    @patch.object(linux_floor, 'inspect')
    def test_std_header_floor_and_nested_cross_objects(self, inspect, confstr):
        install = Path(self.enterContext(TemporaryDirectory()))
        pie = install / 'kova-runtime/std-pie'
        for host, cross in [('aarch64', 'x86_64'), ('x86_64', 'aarch64')]:
            with self.subTest(host=host), patch('platform.machine', return_value=host):
                receipts = pie / f'{host}-linux-gnu/receipts'
                receipts.parent.mkdir(parents=True)
                receipts.write_text('glibc-2.35\n')
                with self.assertRaisesRegex(ValueError, 'glibc 2.34 headers'):
                    linux_floor.check(install, install / 'reader')
                receipts.write_text('glibc-2.34\n')
                member = pie / f'{cross}-linux-musl/math/sin.c.o'
                member.parent.mkdir(parents=True)
                member.touch()
                linux_floor.check(install, install / 'reader')
                inspect.assert_any_call(member, cross=cross)

    def test_native_compiler_and_wrong_reader_member(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        # Avoid distribution-specific startup objects and their build notes.
        subprocess.run(['cc', '-nostdlib', '-Wl,-e,main', '-x', 'c', '-', '-lc', '-o', 'compiler'],
                       cwd=root, check=True, input=b'extern int puts(const char *); int main(void) { return puts("ok"); }')
        linux_floor.inspect(root / 'compiler', compiler=True)
        subprocess.run(['cc', '-c', '-x', 'c', '-', '-o', 'first.o'], cwd=root, check=True, input=b'int x;')
        # Change just e_machine in the second ELF header.
        other = bytearray((root / 'first.o').read_bytes())
        other[18:20] = (183 if platform.machine() == 'x86_64' else 62).to_bytes(2, 'little')
        (root / 'second.o').write_bytes(other)
        subprocess.run(['ar', 'rcs', 'reader.a', 'first.o', 'second.o'], cwd=root, check=True)
        with self.assertRaisesRegex(ValueError, 'expected .* ELF objects'):
            linux_floor.inspect(root / 'reader.a')

    def test_versioned_symbol_in_second_archive_member(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        cc = ['cc', '-c', '-x', 'c', '-', '-o']
        subprocess.run([*cc, 'first.o'], input=b'int first;', cwd=root, check=True)
        for version, storage in [('GLIBC_2.38', 'extern'), ('OTHER_1', 'extern'), ('GLIBC_2.38', '')]:
            source = f'__asm__(".symver future, future@{version}"); {storage} int future; int *p = &future;'
            subprocess.run([*cc, 'second.o'], input=source.encode(), cwd=root, check=True)
            subprocess.run(['ar', 'rcs', 'reader.a', 'first.o', 'second.o'], cwd=root, check=True)
            with self.assertRaisesRegex(ValueError, f'reader.a: unsupported symbol version {version}'):
                linux_floor.inspect(root / 'reader.a')

    def test_new_symbol_in_renamed_library(self):
        # Give the linker a newer libc export without needing a newer host.
        root = Path(self.enterContext(TemporaryDirectory()))
        script = root / 'exports'
        script.write_text('GLIBC_2.35 { global: future; };')
        cc = ['cc', '-nostdlib', '-fPIC', '-shared', '-x', 'c', '-']
        subprocess.run([*cc, '-Wl,-soname,libc.so.6', '-Wl,--version-script=exports', '-o', 'libfuture.so'],
                       input=b'void future(void) {}', cwd=root, check=True)
        subprocess.run([*cc, '-L.', '-lfuture', '-o', 'plugin'], cwd=root, check=True,
                       input=b'extern void future(void); void use(void) { future(); }')
        with self.assertRaisesRegex(ValueError, 'plugin: unsupported symbol version GLIBC_2.35'):
            linux_floor.inspect(root / 'plugin')


class MacosTarget(unittest.TestCase):
    def test_one_compiler_literal(self):
        self.assertEqual(MACOS_MIN, '15.0')
        line = 'pub const MACOS_MIN: String = "15.0"\n'
        for source in ('', line * 2, line + line.replace('15', '16'), line.replace('15.0', '15x0'), '// ' + line):
            with self.subTest(source=source), self.assertRaises(ValueError):
                read_minimum(source)

    @patch('release.archive.subprocess.check_output')
    def test_linked_versions(self, output):
        build = 'Load command 9\n      cmd LC_BUILD_VERSION\n  cmdsize 24\n platform MACOS\n    minos 15.0\n      sdk 15.0\n'
        output.return_value = build
        archive.check_macos_link(archive.ROOT / 'hello', native=True)
        output.return_value = build.replace('sdk 15', 'sdk 26')
        archive.check_macos_link(archive.ROOT / 'kova', native=False)
        for text in ('', build * 2, build + 'cmd LC_BUILD_VERSION\n', build + 'sdk 14.0 unexpected\n',
                     build + 'minos\n', output.return_value, build.replace('minos 15', 'minos 16'),
                     build.replace('sdk 15', 'sdk 14'), build.replace('MACOS', 'IOS')):
            output.return_value = text
            with self.subTest(text=text), self.assertRaises(ValueError):
                archive.check_macos_link(archive.ROOT / 'hello', native=True)


class Notices(unittest.TestCase):
    def test_inventory_without_toolchain(self):
        with TemporaryDirectory() as tmp, patch('release.archive.subprocess.run', side_effect=AssertionError):
            def inventory(platform):
                return {name: path.read_bytes() for name, path in archive.files(platform, Path(tmp))}

            linux = inventory('linux-x86_64')
            self.assertEqual(linux, inventory('linux-arm64'))
            self.assertTrue(linux.pop('licenses/glibc/LICENSES'))
            self.assertEqual(linux, inventory('macos-arm64'))
            for name in ('linux/Linux-syscall-note', 'musl/COPYRIGHT', 'zig/LICENSE', 'compiler-rt/LICENSE.TXT',
                         'compiler-rt/CREDITS.TXT', 'musl-NOTICES'):
                self.assertTrue(linux[f'licenses/{name}'])

    def test_missing_altered_and_unaccounted_notices(self):
        with TemporaryDirectory() as tmp:
            root = Path(tmp)
            for source in [*archive.LICENSES.values(), 'compiler/kova.toml', 'tools/release/notices.sha256',
                           'LICENSE', 'THIRD_PARTY_NOTICES.md', archive.build_runtime.bundle(archive.build_runtime.TARGET)]:
                path = root / source
                path.parent.mkdir(parents=True, exist_ok=True)
                path.symlink_to(archive.ROOT / source)
            (root / 'vendor/cread').mkdir()
            with patch.object(archive, 'ROOT', root):
                def check():
                    archive.notices('linux-x86_64', root)

                check()
                extra = root / 'lib/std/NOTICE'
                extra.touch()
                with self.assertRaisesRegex(ValueError, 'unaccounted licence'):
                    check()
                extra.unlink()
                text = root / 'vendor/aro/LICENSE'
                text.unlink()
                with self.assertRaises(FileNotFoundError):
                    check()
                text.write_text('changed')
                with self.assertRaisesRegex(ValueError, 'release notices changed'):
                    check()
                (root / 'vendor/another').mkdir()
                with self.assertRaisesRegex(ValueError, 'dependencies changed'):
                    check()
