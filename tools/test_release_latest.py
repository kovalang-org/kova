"""release/latest.py: which release the publish step marks latest."""

import importlib.util
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / 'release/latest.py'
spec = importlib.util.spec_from_file_location('release_latest', SCRIPT)
latest = importlib.util.module_from_spec(spec)
spec.loader.exec_module(latest)


class IsLatest(unittest.TestCase):
    def test_first_release(self):
        self.assertTrue(latest.is_latest('0.1.0', []))

    def test_compared_as_versions_not_text(self):
        self.assertTrue(latest.is_latest('0.10.0', ['v0.9.0', 'v0.2.0']))
        self.assertFalse(latest.is_latest('0.9.1', ['v0.10.0', 'v0.9.0']))
        self.assertFalse(latest.is_latest('1.9.9', ['v2.0.0']))
        self.assertTrue(latest.is_latest('2.0.0', ['v1.99.99']))

    def test_a_rerun_of_its_own_version(self):
        self.assertTrue(latest.is_latest('0.3.0', ['v0.2.0', 'v0.3.0']))

    def test_a_pre_release_is_never_latest(self):
        self.assertFalse(latest.is_latest('0.3.0-rc.1', []))
        self.assertFalse(latest.is_latest('0.3.0-rc.1', ['v0.2.0']))

    def test_pre_release_tags_and_other_tags_do_not_count(self):
        self.assertTrue(latest.is_latest('0.2.1', ['v0.2.0', 'v0.3.0-rc.1', 'v9', 'vnext', 'x1.0.0', 'v1.0']))

    def test_build_metadata_is_ignored(self):
        self.assertTrue(latest.is_latest('0.3.0+abc', ['v0.2.0+zzz']))
        self.assertFalse(latest.is_latest('0.3.0+abc', ['v0.4.0+1']))

    def test_a_version_that_is_not_one_is_an_error(self):
        with self.assertRaises(ValueError):
            latest.is_latest('0.3', [])


class FromOrigin(unittest.TestCase):
    """The script as the workflow runs it: in a clone, against origin's tags."""

    def run_script(self, tags, version, lose_origin=False):
        with tempfile.TemporaryDirectory() as scratch:
            origin, clone = Path(scratch, 'origin'), Path(scratch, 'clone')
            git = ['git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'init.defaultBranch=main']
            subprocess.run([*git, 'init', '-q', str(origin)], check=True)
            subprocess.run([*git, '-C', str(origin), 'commit', '-q', '--allow-empty', '-m', 'x'], check=True)
            for tag in tags:  # an annotated tag too, whose peeled `^{}` line ls-remote prints without --refs
                subprocess.run([*git, '-C', str(origin), 'tag', '-a', '-m', tag, tag], check=True)
            subprocess.run([*git, 'clone', '-q', str(origin), str(clone)], check=True)
            if lose_origin:
                shutil.rmtree(origin)
            return subprocess.run([sys.executable, '-B', str(SCRIPT), version], cwd=clone,
                                  capture_output=True, text=True)

    def test_answers_from_origin_tags(self):
        self.assertEqual(self.run_script(['v0.9.0', 'v0.10.0'], '0.9.1').stdout, 'false\n')
        self.assertEqual(self.run_script(['v0.9.0', 'other'], '0.10.0').stdout, 'true\n')

    def test_an_unreadable_origin_fails(self):
        # A clone whose origin is gone: unlike a directory outside any clone, git can't find some other repository
        # around it (a temporary directory may sit inside one) and answer from that one's origin.
        run = self.run_script(['v0.1.0'], '0.1.0', lose_origin=True)
        self.assertNotEqual(run.returncode, 0)
        self.assertEqual(run.stdout, '')


if __name__ == '__main__':
    unittest.main()
