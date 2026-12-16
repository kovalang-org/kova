import contextlib
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import unittest

import baseline
import seam_fixtures

COMMIT = 'c' * 40
WORKER = '''
from pathlib import Path
import sys
from baseline import share

root, commit, name, dest = sys.argv[1:]

def build(staging, fds):
    (staging / 'out').mkdir()
    (staging / 'out' / 'receipt').write_text(name)
    print('staged', flush=True)
    sys.stdin.readline()
    return staging / 'out'

share(Path(root), commit, name, {'name': name}, build, Path(dest), 'store')
print((Path(dest) / 'receipt').read_text(), flush=True)
'''


def empty(staging, fds):
    (staging / 'out').mkdir()
    return staging / 'out'


def key(n):
    return f'{n:x}' * 64


class Share(unittest.TestCase):
    def line(self, proc):
        self.assertTrue(select.select([proc.stdout], [], [], 10)[0], 'timed out waiting for worker')
        return proc.stdout.readline().decode().strip()

    def worker(self, stack, root, name, commit=COMMIT):
        dest = Path(root) / 'out' / f'{name}-{len(stack._exit_callbacks)}'
        proc = subprocess.Popen([sys.executable, '-B', '-c', WORKER, root / 'store', commit, name, dest],
                                cwd=Path(baseline.__file__).parent,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        stack.enter_context(proc)
        stack.callback(proc.kill)
        return proc

    def test_hit_copies_identical_files_without_building(self):
        with tempfile.TemporaryDirectory() as tmp:
            root, builds = Path(tmp), []

            def build(staging, fds):
                builds.append(fds)
                (staging / 'out/one').mkdir(parents=True)
                (staging / 'out/one/front-0.ksf').write_bytes(b'KSF\x03rows')
                return staging / 'out'

            with contextlib.redirect_stdout(None):
                for dest in ('first', 'second'):
                    baseline.share(root / 'store', COMMIT, key(1), {'k': 1}, build, root / dest, 'store')
                baseline.share(root / 'store', COMMIT, key(2), {'k': 2}, build, root / 'other', 'store')
            self.assertEqual(len(builds), 2)
            self.assertEqual(len(builds[0]), 2)
            first, second = (sorted((p.relative_to(root / d), p.read_bytes()) for p in (root / d).rglob('*')
                                    if p.is_file()) for d in ('first', 'second'))
            self.assertEqual(first, second)
            self.assertFalse((root / 'store' / COMMIT / f'{key(1)}.work').exists())

    def test_concurrent_misses_build_once_and_other_entries_do_not_wait(self):
        for crash in (False, True):
            with self.subTest(crash=crash), tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack:
                root = Path(tmp)
                producer = self.worker(stack, root, key(1))
                self.assertIn('capture', self.line(producer))
                self.assertEqual(self.line(producer), 'staged')
                waiter = self.worker(stack, root, key(1))
                self.assertIn('waiting for another capture', self.line(waiter))
                other = self.worker(stack, root, key(2))
                self.assertIn('capture', self.line(other))
                self.assertEqual(self.line(other), 'staged')
                other.stdin.close()
                self.assertEqual(self.line(other), key(2))
                if crash:
                    producer.kill()
                    self.assertIn('capture', self.line(waiter))
                    self.assertEqual(self.line(waiter), 'staged')
                    waiter.stdin.close()
                else:
                    producer.stdin.close()
                    self.assertEqual(self.line(producer), key(1))
                    self.assertIn('reuse', self.line(waiter))
                self.assertEqual(self.line(waiter), key(1))
                self.assertEqual(waiter.wait(timeout=10), 0)

    def test_eviction_skips_a_commit_under_lease(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack:
            root = Path(tmp)
            store = root / 'store'
            leased = 'a' * 40
            producer = self.worker(stack, root, key(1), leased)
            self.assertIn('capture', self.line(producer))
            self.assertEqual(self.line(producer), 'staged')
            for i in range(baseline.KEEP_COMMITS + 1):
                with contextlib.redirect_stdout(None):
                    baseline.share(store, f'{i}' * 40, key(1), {}, empty, root / f'n{i}', 'store')
            self.assertTrue((store / leased).is_dir())
            producer.stdin.close()
            self.assertEqual(self.line(producer), key(1))
            # Publishing made it the newest; it leaves once it is the oldest of too many.
            for i in range(baseline.KEEP_COMMITS):
                with contextlib.redirect_stdout(None):
                    baseline.share(store, 'bcdef'[i] * 40, key(1), {}, empty, root / f'm{i}', 'store')
            commits = {p.name for p in store.iterdir() if p.is_dir()}
            self.assertEqual(len(commits), baseline.KEEP_COMMITS)
            self.assertNotIn(leased, commits)
            self.assertFalse((store / f'{leased}.lease').exists())


class Key(unittest.TestCase):
    def test_input_identity_covers_bytes_names_modes_and_links(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / 'app'
            (root / 'src').mkdir(parents=True)
            source = root / 'src/main.kova'
            source.write_text('fn main() {}\n')
            seen = {seam_fixtures.tree_digest(root)}
            for change in (lambda: source.write_text('fn main() { }\n'), lambda: source.chmod(0o755),
                           lambda: (root / 'link').symlink_to('src'),
                           lambda: ((root / 'link').unlink(), (root / 'link').symlink_to('src/main.kova')),
                           lambda: source.rename(root / 'src/other.kova')):
                change()
                seen.add(seam_fixtures.tree_digest(root))
            self.assertEqual(len(seen), 6)

    def test_capture_gets_exactly_the_keyed_flags(self):
        parser = seam_fixtures.arguments()
        named = set()
        for argv in ([], ['--release', '--out-of-line', 'app::separate'], ['--release', '--budget'], ['--warm'],
                     ['--invalid'], ['--archive'], ['--pack'], ['--link-refused'], ['--no-prefix'], ['--plan-refused'],
                     ['--library']):
            with self.subTest(argv=argv):
                flags = seam_fixtures.capture_flags(parser.parse_args(['--main', 'HEAD', 'in', 'out', *argv]))
                again = parser.parse_args(['k', 'in', 'out', *seam_fixtures.flag_argv(flags)])
                self.assertEqual(seam_fixtures.capture_flags(again), flags)
                named |= set(flags)
        self.assertEqual(named, {'release', 'invalid', 'warm', 'archive', 'out_of_line', 'budget', 'pack',
                                 'link_refused', 'no_prefix', 'plan_refused', 'library'})

    def test_a_new_unset_flag_keeps_existing_keys(self):
        old, new = seam_fixtures.arguments(), seam_fixtures.arguments()
        new.add_argument('--new-switch', action='store_true')
        new.add_argument('--new-value')
        for argv in ([], ['--release', '--out-of-line', 'app::separate'], ['--warm']):
            with self.subTest(argv=argv):
                flags = [seam_fixtures.capture_flags(parser.parse_args(['--main', 'HEAD', 'in', 'out', *argv]))
                         for parser in (old, new)]
                self.assertEqual(*flags)
                self.assertEqual(*map(baseline.digest, flags))


if __name__ == '__main__':
    unittest.main()
