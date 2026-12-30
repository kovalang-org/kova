from pathlib import Path
import struct
import tarfile
from tempfile import TemporaryDirectory
import unittest

from release import ios_kits, kits, linux_kits, macos_floor


def image(*commands, kind=2):
    body = b''.join(commands)
    return struct.pack('<8I', 0xfeedfacf, 0x100000c, 0, kind, len(commands), len(body), 0, 0) + body


class MacFloor(unittest.TestCase):
    def test_only_the_system_loader_and_library(self):
        build = struct.pack('<6I', 0x32, 24, 1, 15 << 16, 27 << 16, 0)
        uuid = struct.pack('<II16s', 0x1b, 24, bytes(range(16)))
        loader = struct.pack('<III20s', 0xe, 32, 12, b'/usr/lib/dyld')
        lib = struct.pack('<6I32s', 0xc, 56, 24, 2, 0, 1 << 16, b'/usr/lib/libSystem.B.dylib')
        valid = image(build, uuid, loader, lib)
        macos_floor.inspect(valid, 'kova', 2)
        for bad in (image(build, loader, lib), image(build, build, uuid, loader, lib),
                    image(build, uuid, loader, lib, uuid), image(build, uuid, loader, lib, lib),
                    image(build, uuid, loader, lib, struct.pack('<II', 0x8000001c, 8)),
                    image(build, uuid, loader, lib[:20] + struct.pack('<I', 2 << 16) + lib[24:]),
                    image(build[:20] + struct.pack('<I', 1), uuid, loader, lib),
                    valid.replace(b'libSystem', b'libFuture'), valid.replace(b'dyld', b'fake'),
                    b'\xca\xfe\xba\xbe' + valid[4:], valid.replace(build, build.replace(b'\x0f', b'\x10'))):
            with self.subTest(bad=bad), self.assertRaises(ValueError):
                macos_floor.inspect(bad, 'kova', 2)

    def test_renaming_does_not_hide_extra_images(self):
        directory = Path(self.enterContext(TemporaryDirectory()))
        extra = directory / 'unlisted'
        for header in (image(), b'\xca\xfe\xba\xbe', b'!<arch>\n'):
            extra.write_bytes(header)
            with self.assertRaisesRegex(ValueError, 'unlisted'):
                macos_floor.reject_extra_images(directory, set())

    def test_ios_platform_and_minimum_for_every_object(self):
        def obj(platform, minor):
            build = struct.pack('<6I', 0x32, 24, platform, 17 << 16 | minor << 8, 27 << 16, 0)
            return image(build, kind=1)

        for platform, other in ((2, 7), (7, 2)):
            macos_floor.inspect(obj(platform, 4), 'member', 1, platform, '17.4')
            for bad in (obj(other, 4), obj(platform, 5)):
                with self.assertRaisesRegex(ValueError, 'version'):
                    macos_floor.inspect(bad, 'member', 1, platform, '17.4')

    def test_ios_transfer_requires_both_complete_library_sets(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        dest = root / 'runtime'
        dest.mkdir()
        archive = root / 'ios.tar.gz'
        source = root / 'source'
        for target in ('aarch64-ios', 'aarch64-ios-simulator'):
            folder = source / target
            folder.mkdir(parents=True)
            for name in kits.INSTALL:
                (folder / name).write_bytes(b'!<arch>\n' + target.encode())

        def pack():
            with tarfile.open(archive, 'w:gz') as tar:
                tar.add(source, 'current')
            return kits.build_runtime.digest(archive)

        digest = pack()
        with self.assertRaisesRegex(ValueError, 'commit'):
            ios_kits.install(dest, 'old', archive, digest)
        member = folder / 'libkova-std.a'
        member.unlink()
        changed = pack()
        with self.assertRaisesRegex(ValueError, 'SHA-256'):
            ios_kits.install(dest, 'current', archive, digest)
        with self.assertRaisesRegex(ValueError, 'unexpected iOS archives'):
            ios_kits.install(dest, 'current', archive, changed)
        member.write_bytes(b'!<arch>\n')
        with self.assertRaisesRegex(ValueError, 'invalid iOS archive'):
            ios_kits.install(dest, 'current', archive, pack())
        member.write_bytes(b'!<arch>\nsimulator')
        extra = folder / 'extra.a'
        extra.touch()
        with self.assertRaisesRegex(ValueError, 'unexpected iOS archives'):
            ios_kits.install(dest, 'current', archive, pack())
        self.assertEqual(list(dest.iterdir()), [])
        extra.unlink()
        ios_kits.install(dest, 'current', archive, pack())
        self.assertEqual((dest / folder.name / member.name).read_bytes(), member.read_bytes())

    def test_linux_transfer_is_bound_to_digest_and_commit(self):
        root = Path(self.enterContext(TemporaryDirectory()))
        assets = root / 'assets'
        assets.mkdir()
        kits = root / 'kits.tar.gz'
        names = {'include', 'aarch64-linux-musl', 'x86_64-linux-musl', 'browser-wasm', 'x86_64-windows', 'aarch64-windows'}
        with tarfile.open(kits, 'w:gz') as tar:
            for name in sorted(names):
                tar.add(assets, f'current/{name}')
        digest = linux_kits.runtime.digest(kits)
        with self.assertRaisesRegex(ValueError, 'SHA-256'):
            linux_kits.install(assets, 'current', kits, 'wrong')
        with self.assertRaisesRegex(ValueError, 'commit'):
            linux_kits.install(assets, 'old', kits, digest)
        self.assertEqual(list(assets.iterdir()), [])
        linux_kits.install(assets, 'current', kits, digest)
        self.assertEqual({p.name for p in assets.iterdir()}, names)
        with tarfile.open(kits, 'w:gz') as tar:
            tar.add(assets, 'current')
            tar.add(assets, 'old')
        with self.assertRaisesRegex(ValueError, 'commit'):
            linux_kits.install(assets, 'current', kits, linux_kits.runtime.digest(kits))
