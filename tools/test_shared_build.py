"""Tests for shared_build.py: copying a stored install into a checkout, and what a store keeps."""

import os
from pathlib import Path
import subprocess
import tempfile
import time
import unittest

import shared_build

GIT = ['git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false']


class SharedBuildTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory(prefix='shared-build.')))

    def test_an_install_names_the_checkout_it_is_copied_for(self):
        install, root, into = (self.tmp / name for name in ('install', 'checkout', 'into'))
        (install / 'bin/kova-runtime').mkdir(parents=True)
        (install / 'bin/kova').write_text('new')
        (install / 'bin/kova').chmod(0o755)
        (install / 'bin/link').symlink_to('kova')
        (install / shared_build.COMMIT).write_text('the building checkout\n')
        (into / 'bin').mkdir(parents=True)
        (into / 'bin/kova').write_text('old')
        (into / 'kept').touch()
        old = (into / 'bin/kova').stat().st_ino
        subprocess.run(['git', 'init', '-q', root], check=True)
        (root / 'file').write_text('text')
        subprocess.run([*GIT, '-C', root, 'add', '-A'], check=True)
        subprocess.run([*GIT, '-C', root, 'commit', '-qm', 'one'], check=True)
        head = subprocess.check_output(['git', '-C', root, 'rev-parse', 'HEAD'], text=True)
        shared_build.materialize(install, into, root)
        self.assertEqual((into / 'bin/kova').read_text(), 'new')
        self.assertNotEqual((into / 'bin/kova').stat().st_ino, old)
        self.assertTrue(os.access(into / 'bin/kova', os.X_OK))
        self.assertEqual(os.readlink(into / 'bin/link'), 'kova')
        self.assertTrue((into / 'kept').exists())
        self.assertEqual((into / shared_build.COMMIT).read_text(), head)
        (root / 'file').write_text('dirty')
        shared_build.materialize(install, into, root)
        self.assertEqual((into / shared_build.COMMIT).read_text(), head + 'modified\n')

    def test_the_store_keeps_the_installs_used_last(self):
        used = 'f' * 64
        for i, name in enumerate([used, *(f'{i:064x}' for i in range(shared_build.KEEP + 1))]):
            entry = self.tmp / name
            entry.mkdir()
            os.utime(entry, (time.time() - 100 + i, time.time() - 100 + i))
        stopped = self.tmp / f'stage-{1:064x}'
        stopped.mkdir()
        shared_build.prune(self.tmp, used)
        kept = sorted(p.name for p in self.tmp.glob('[0-9a-f]*'))
        self.assertEqual(kept, sorted([used, *(f'{i:064x}' for i in range(2, shared_build.KEEP + 1))]))
        self.assertFalse(stopped.exists())
        shared_build.prune(self.tmp, used, 2)
        self.assertEqual(sorted(p.name for p in self.tmp.glob('[0-9a-f]*')),
                         sorted([used, f'{shared_build.KEEP:064x}']))


if __name__ == '__main__':
    unittest.main()
