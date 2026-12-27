"""Tests for shared_build.py: copying a stored install into a checkout, and what a store keeps."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

from executable import copy_executable
import shared_build

GIT = ['git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false']


class SharedBuildTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory(prefix='shared-build.')))

    @unittest.skipUnless(sys.platform == 'linux', 'Linux refuses to run a file still open for writing')
    def test_exec_with_a_fork_beside_the_copy(self):
        target = self.tmp / 'private copy'
        read, write = os.pipe()
        children = []

        def fork():
            pid = os.fork()
            if not pid:
                os.close(write)
                os.read(read, 1)
                os._exit(0)
            children.append(pid)

        # Hold a sibling before exec, exactly when it would inherit a writer.
        original = open

        def opening(path, mode='r', *args, **kwargs):
            file = original(path, mode, *args, **kwargs)
            if path == target and file.writable():
                fork()
            return file

        try:
            fork()
            with mock.patch('builtins.open', opening), mock.patch('io.open', opening):
                shared_build.clone(Path('/bin/true'), target)
                subprocess.run([target], check=True)
                target.unlink()
                copy_executable(Path('/bin/true').read_bytes(), target)
                subprocess.run([target], check=True)
        finally:
            os.close(write)
            os.close(read)
            for pid in children:
                os.waitpid(pid, 0)

    def test_clone_follows_a_program_link_but_never_overwrites_one(self):
        source, link, target = (self.tmp / name for name in ('program', 'link', 'copy'))
        source.write_bytes(b'program')
        source.chmod(0o551)
        link.symlink_to(source)
        shared_build.clone(link, target)
        self.assertFalse(target.samefile(source))
        self.assertEqual(target.stat().st_mode, source.stat().st_mode)
        self.assertEqual(target.read_bytes(), source.read_bytes())
        with self.assertRaises(FileExistsError):
            shared_build.clone(target, link)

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
