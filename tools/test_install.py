"""install.sh: installs, updates and refuses, from fake archives served as file:// URLs."""

import hashlib
import io
import os
import platform
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / 'install.sh'
TARGET = {('Linux', 'x86_64'): 'linux-x86_64', ('Linux', 'aarch64'): 'linux-arm64',
          ('Darwin', 'arm64'): 'macos-arm64'}.get((platform.system(), platform.machine()))


def fake_archive(version):
    """An archive like the release's, whose `kova` is a shell script that prints `kova VERSION`."""
    top = f'kova-{TARGET}'
    packed = io.BytesIO()
    with tarfile.open(fileobj=packed, mode='w:gz') as tar:
        for name, data, mode in ((f'{top}/kova', f'#!/bin/sh\necho "kova {version}"\n', 0o755),
                                 (f'{top}/kova-runtime/commit', '0' * 40 + '\n', 0o644)):
            entry = tarfile.TarInfo(name)
            entry.size, entry.mode = len(data), mode
            tar.addfile(entry, io.BytesIO(data.encode()))
    return packed.getvalue()


@unittest.skipUnless(TARGET, 'install.sh supports only Linux and Apple-silicon macOS')
@unittest.skipUnless(shutil.which('curl') or shutil.which('wget'), 'install.sh downloads with curl or wget')
class Install(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.home = self.root / 'home'
        self.home.mkdir()

    def publish(self, version, sums=None):
        dist = self.root / version
        dist.mkdir(exist_ok=True)
        data = fake_archive(version)
        (dist / f'kova-{TARGET}.tar.gz').write_bytes(data)
        digest = sums or hashlib.sha256(data).hexdigest()
        (dist / 'SHA256SUMS').write_text(f'{digest}  kova-{TARGET}.tar.gz\n')
        return dist

    def install(self, dist, **env):
        env = {'HOME': str(self.home), 'PATH': os.environ['PATH'], 'KOVA_DOWNLOAD_URL': dist.as_uri(), **env}
        return subprocess.run(['sh', str(SCRIPT)], env=env, capture_output=True, text=True)

    def kova(self):
        link = self.home / '.local/bin/kova'
        return subprocess.run([str(link)], capture_output=True, text=True, check=True).stdout.strip()

    def test_installs_then_updates_in_place(self):
        run = self.install(self.publish('0.1.0'))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn('Installed kova 0.1.0', run.stdout)
        self.assertEqual(self.kova(), 'kova 0.1.0')
        run = self.install(self.publish('0.2.0'))
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(self.kova(), 'kova 0.2.0')
        self.assertEqual(sorted(p.name for p in self.home.iterdir()), ['.kova', '.local'])  # no work directory left

    def test_a_wrong_checksum_installs_nothing(self):
        run = self.install(self.publish('0.1.0', sums='0' * 64))
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("SHA-256 is", run.stderr)
        self.assertFalse((self.home / '.kova').exists())
        self.assertFalse((self.home / '.local/bin/kova').exists())

    def test_a_directory_that_isnt_an_install_is_kept(self):
        mine = self.home / 'mine'
        mine.mkdir()
        (mine / 'notes.txt').write_text('keep')
        run = self.install(self.publish('0.1.0'), KOVA_INSTALL=str(mine))
        self.assertNotEqual(run.returncode, 0)
        self.assertIn("isn't a Kova install", run.stderr)
        self.assertEqual((mine / 'notes.txt').read_text(), 'keep')

    def test_a_bin_dir_off_the_path_is_named(self):
        run = self.install(self.publish('0.1.0'), PATH='/usr/bin:/bin')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("isn't on your PATH", run.stdout)


if __name__ == '__main__':
    unittest.main()
