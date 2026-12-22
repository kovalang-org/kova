"""Checks for kova_at with a fake builder; run with python3 -B tools/test_kova_at.py."""

import os
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import threading
import time
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parent))
import kova_at  # noqa: E402

SHA = 'c3f294cd5f86ac77a3ec2488e46c30fd5a6c335a'
SEED = '5e' * 32


class FakeBuilder:
    """Records builds; each writes bin/kova after DELAY seconds, or raises if told to fail."""

    def __init__(self, delay=0.0, fail=False):
        self.calls, self.delay, self.fail, self.started = [], delay, fail, threading.Event()

    def __call__(self, sha, prefix):
        self.calls.append(sha)
        self.started.set()
        time.sleep(self.delay)
        if self.fail:
            raise subprocess.CalledProcessError(1, ['build'])
        (prefix / 'bin').mkdir(parents=True, exist_ok=True)
        (prefix / 'bin/kova').write_text('kova')
        return SEED


def install(base, builder, sha=SHA):
    return kova_at.install(sha, base=base, builder=builder)


class Install(unittest.TestCase):
    def setUp(self):
        self.tmp = TemporaryDirectory()
        self.base = Path(self.tmp.name) / 'kova-base'

    def tearDown(self):
        self.tmp.cleanup()

    def test_concurrent_callers_for_one_commit_share_one_build(self):
        builder, results = FakeBuilder(delay=0.5), []
        first = threading.Thread(target=lambda: results.append(install(self.base, builder)))
        first.start()
        self.assertTrue(builder.started.wait(5))
        # Starts while the first holds the lock mid-build, so it waits rather than seeing a stamp.
        second = threading.Thread(target=lambda: results.append(install(self.base, builder)))
        second.start()
        first.join(), second.join()
        prefix = self.base / f'{SHA[:9]}-release'
        self.assertEqual(builder.calls, [SHA])
        self.assertEqual(results, [prefix, prefix])
        self.assertEqual((prefix / 'REVISION').read_text(), f'{SHA}\nrelease\nseed {SEED}\n')

    def test_a_complete_install_is_returned_without_building(self):
        install(self.base, FakeBuilder())
        start = time.monotonic()
        prefix = install(self.base, FakeBuilder(fail=True))
        self.assertLess(time.monotonic() - start, 0.5)
        self.assertTrue((prefix / 'bin/kova').is_file())

    def test_a_failed_build_leaves_no_stamp_and_the_next_caller_rebuilds(self):
        prefix = self.base / f'{SHA[:9]}-release'
        (prefix / 'bin').mkdir(parents=True)
        (prefix / 'REVISION').write_text(f'{"0" * 40}\nrelease\nseed {SEED}\n')  # another commit's stamp
        with self.assertRaises(subprocess.CalledProcessError):
            install(self.base, FakeBuilder(fail=True))
        self.assertFalse((prefix / 'REVISION').exists())
        builder = FakeBuilder()
        install(self.base, builder)
        self.assertEqual(len(builder.calls), 1)


class Resolve(unittest.TestCase):
    def test_head_with_uncommitted_tracked_changes_is_refused(self):
        with TemporaryDirectory() as folder:
            repo = Path(folder)
            git = lambda *a: subprocess.run(['git', '-C', folder, *a], check=True, capture_output=True)  # noqa: E731
            git('init', '-q')
            (repo / 'f').write_text('1')
            git('add', 'f')
            git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-qm', 'one')
            head = kova_at.resolve('HEAD', repo)
            (repo / 'untracked').write_text('x')
            self.assertEqual(kova_at.resolve('HEAD', repo), head)
            (repo / 'f').write_text('2')
            with self.assertRaisesRegex(SystemExit, 'uncommitted'):
                kova_at.resolve('HEAD', repo)
            with self.assertRaisesRegex(SystemExit, 'names no commit'):
                kova_at.resolve('nope', repo)


class Buildable(unittest.TestCase):
    def test_a_commit_without_the_seed_release_recipe_is_refused(self):
        with TemporaryDirectory() as folder:
            repo = Path(folder)
            git = lambda *a: subprocess.run(['git', '-C', folder, *a], check=True, capture_output=True)  # noqa: E731
            commit = lambda: git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-qm', 'one')  # noqa: E731
            git('init', '-q')
            for text in (None, 'def capture(source, proof):\n'):  # no recipe, then one from a private seed alone
                recipe = repo / (kova_at.RECIPE if text else 'build.zig')
                recipe.parent.mkdir(parents=True, exist_ok=True)
                recipe.write_text(text or '')
                git('add', '.')
                commit()
                with self.subTest(text=text), self.assertRaisesRegex(SystemExit, 'only Zig builds it'):
                    kova_at.buildable(kova_at.resolve('HEAD', repo), repo)
            recipe.write_text('def shadow(source, proof):\n')
            git('add', '.')
            commit()
            kova_at.buildable(kova_at.resolve('HEAD', repo), repo)


class Prune(unittest.TestCase):
    def test_removes_only_old_unlocked_installs_of_its_own_naming(self):
        with TemporaryDirectory() as folder:
            base = Path(folder)
            old, fresh, busy, other = (base / n for n in ('aaaaaaaaa-ReleaseFast', 'bbbbbbbbb-release',
                                                           'ccccccccc-release', 'ddddddddd-noverify-ReleaseFast'))
            for prefix in (old, fresh, busy, other):
                prefix.mkdir()
                (prefix / 'REVISION').write_text('x')
            long_ago = time.time() - 10 * 86400
            for path in (old, busy, other):
                os.utime(path / 'REVISION', (long_ago, long_ago))
                os.utime(path, (long_ago, long_ago))
            with open(kova_at.lock_path(base, busy.name), 'w') as lock:
                kova_at.fcntl.flock(lock, kova_at.fcntl.LOCK_EX)
                self.assertEqual(kova_at.prune(7, base=base), [old])
            self.assertEqual(sorted(p.name for p in base.iterdir() if p.is_dir()),
                             [fresh.name, busy.name, other.name])


if __name__ == '__main__':
    unittest.main()
