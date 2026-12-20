from pathlib import Path
import struct
from tempfile import TemporaryDirectory
import unittest

from check_cread_archive import VENDOR, check_macos


class MacReader(unittest.TestCase):
    def test_newer_deployment_target_in_either_object(self):
        archive = (VENDOR / 'macos-arm64/libkova_cread.a').read_bytes()
        # LC_BUILD_VERSION, no tools, macOS. Change just one minimum at a time.
        command = struct.pack('<III', 0x32, 24, 1)
        self.assertEqual(archive.count(command), 2)
        with TemporaryDirectory() as tmp:
            path = Path(tmp) / 'reader.a'
            for offset in (archive.index(command), archive.rindex(command)):
                changed = bytearray(archive)
                struct.pack_into('<I', changed, offset + len(command), 27 << 16 | 2 << 8)
                path.write_bytes(changed)
                with self.assertRaisesRegex(SystemExit, 'build version'):
                    check_macos(path)
