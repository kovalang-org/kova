from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

from macos_target import MACOS_MIN, read_minimum
from release import archive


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
