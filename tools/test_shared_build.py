"""Tests for shared_build.py: its key, its store, and the build inputs it names."""

from contextlib import redirect_stdout
import io
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import unittest
from unittest.mock import patch

import shared_build
import zig_reference

# Paths build.zig names for steps other than those fast installs (or names that aren't paths).
NOT_INSTALL = {
    'bench/install_pilot.py', 'tests/cases', 'tests/probes/run.py', 'tools/check_docs.py',
    'tools/check_docs_integration.py', 'tools/difftest.py', 'tools/doc_links.py', 'tools/src_map.py',
    'tools/tls_suites/{s}', 'tools/selfhost/fixture-schema.txt',
    'compiler',  # a cache option's name
}
FAKE_ZIG = r'''#!/usr/bin/env python3
import os, sys, time
from pathlib import Path
here = Path(__file__).resolve().parent.parent
assert 'KOVA_LANDING' not in os.environ and 'KOVA_TOOL_LINKER_DIR' not in os.environ
if sys.argv[1] == 'env':
    print(f'.{{\n    .zig_exe = "{here}/bin/zig",\n    .lib_dir = "{here}/ziglib",\n'
          f'    .version = "{(here / "version").read_text().strip()}",\n}}')
    raise SystemExit
with (here / 'builds').open('a') as log:
    log.write(' '.join(sys.argv[1:]) + '\n')
time.sleep(float(os.environ.get('FAKE_SLEEP', '0')))
if touch := os.environ.get('FAKE_TOUCH'):
    Path(touch).write_text('edited during the build\n')
if os.environ.get('FAKE_FAIL'):
    raise SystemExit(3)
prefix = Path(sys.argv[sys.argv.index('--prefix') + 1])
(prefix / 'bin/kova-runtime').mkdir(parents=True)
(prefix / 'bin/kova').write_text('kova from ' + (Path.cwd() / 'src/main.zig').read_text())
(prefix / 'bin/kova').chmod(0o755)
(prefix / 'bin/kova-runtime/libkova.a').write_text('runtime\n')
(prefix / 'bin/kova-runtime/commit').write_text('the building checkout\n')
'''
GIT = ['git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'commit.gpgsign=false']


class SharedBuildTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(self.enterContext(tempfile.TemporaryDirectory(prefix='shared-build.')))
        (self.tmp / 'bin').mkdir()
        zig = self.tmp / 'bin/zig'
        zig.write_text(FAKE_ZIG)
        zig.chmod(0o755)
        (self.tmp / 'ziglib').mkdir()
        (self.tmp / 'ziglib/std.zig').write_text('std\n')
        (self.tmp / 'version').write_text('0.17.1\n')
        self.store = self.tmp / 'store'
        self.env = {k: v for k, v in os.environ.items() if not k.startswith(('KOVA_', 'ZIG_', 'FAKE_'))}
        self.env['PATH'] = f'{self.tmp / "bin"}{os.pathsep}{self.env["PATH"]}'
        self.a, self.b = self.checkout('a'), self.checkout('b')

    def checkout(self, name):
        root = self.tmp / name
        for path, text in (('build.zig', 'build\n'), ('src/main.zig', 'main\n'), ('lib/std/list.kova', 'list\n'),
                           ('docs/guide.md', 'guide\n'), ('vendor/aro/aro.zig', 'aro\n'),
                           ('tools/static_archive.zig', 'archive\n'), ('tools/test.py', 'test\n'),
                           ('compiler/src/main.kova', 'main\n'), ('.gitignore', '*.ignored\nzig-out/\n')):
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).write_text(text)
        subprocess.run(['git', 'init', '-q', root], check=True)
        subprocess.run([*GIT, '-C', root, 'add', '-A'], check=True)
        subprocess.run([*GIT, '-C', root, 'commit', '-qm', name], check=True)
        return root

    def key(self, root, args=('install',), env=None):
        return shared_build.baseline.digest(shared_build.inputs(root, list(args), env or self.env))

    def test_hosted_reference_key_tracks_tool_bytes_not_inodes(self):
        env = dict(self.env, GITHUB_ACTIONS='true', SHARD='zig-reference')
        original = self.key(self.a, env=env)
        std = self.tmp / 'ziglib/std.zig'
        std.unlink()
        std.write_text('std\n')
        self.assertEqual(self.key(self.a, env=env), original)
        std.write_text('new\n')
        self.assertNotEqual(self.key(self.a, env=env), original)

    def test_the_workflow_imports_it_from_the_root(self):
        env = {k: v for k, v in os.environ.items() if k != 'PYTHONPATH'}
        result = subprocess.run([sys.executable, '-c', 'from tools.shared_build import STORE; print(STORE)'],
                                cwd=shared_build.ROOT, env=env, capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stdout.strip()), (0, str(shared_build.STORE)), result.stderr)

    def test_key_tracks_install_format_not_the_wrapper_script(self):
        base = self.key(self.a)
        tool = self.b / 'tools/shared_build.py'
        tool.write_text(Path(shared_build.__file__).read_text() + '\n# unrelated edit\n')
        with patch.object(shared_build, '__file__', str(tool)):
            self.assertEqual(self.key(self.b), base)
        with patch.object(shared_build, 'INSTALL_FORMAT', 'incompatible'):
            self.assertNotEqual(self.key(self.b), base)

    def test_priority_and_native_linker_never_reach_zig_or_change_the_key(self):
        with patch.dict(self.env, KOVA_LANDING='1', KOVA_TOOL_LINKER_DIR='/some/linker'):
            self.assertIn('shared build: miss', self.run_in(self.a)[1])
        self.assertIn('shared build: hit', self.run_in(self.b)[1])

    def test_thin_check_environment_does_not_change_the_key(self):
        base = self.key(self.a)
        thin = dict(self.env, KOVA_SELFHOST_STD_SOURCE='/some/std', KOVA_SELFHOST_STD_PREFIX='/some/image',
                    KOVA_SELFHOST_INVENTORY='/dev/stderr')
        self.assertEqual(self.key(self.a, env=thin), base)
        self.assertNotEqual(self.key(self.a, env=dict(thin, ZIG_GLOBAL_CACHE_DIR='/other/cache')), base)

    def run_in(self, root, *args):
        out = io.StringIO()
        with redirect_stdout(out):
            status = shared_build.run(['zig', 'build', 'install', *args], root, self.store, self.env)
        return status, out.getvalue()

    def builds(self):
        log = self.tmp / 'builds'
        return log.read_text().splitlines() if log.exists() else []

    def head(self, root):
        return subprocess.check_output(['git', '-C', root, 'rev-parse', 'HEAD'], text=True)

    def test_a_second_checkout_installs_the_first_ones_build(self):
        (self.b / 'compiler/src/main.kova').write_text('only Kova source changed\n')
        status, out = self.run_in(self.a)
        self.assertEqual((status, len(self.builds())), (0, 1))
        self.assertIn('shared build: miss', out)
        status, out = self.run_in(self.b)
        self.assertEqual((status, len(self.builds())), (0, 1))
        self.assertIn('shared build: hit', out)
        for root in (self.a, self.b):
            self.assertEqual((root / 'zig-out/bin/kova').read_text(), 'kova from main\n')
            self.assertTrue(os.access(root / 'zig-out/bin/kova', os.X_OK))
            self.assertEqual((root / 'zig-out/bin/kova-runtime/libkova.a').read_text(), 'runtime\n')
        # The commit is each checkout's own, as build.zig writes it.
        self.assertEqual((self.a / 'zig-out/bin/kova-runtime/commit').read_text(), self.head(self.a))
        self.assertEqual((self.b / 'zig-out/bin/kova-runtime/commit').read_text(), self.head(self.b) + 'modified\n')
        # Another set of build steps is another install; a source change is another key.
        self.assertIn('shared build: miss', self.run_in(self.b, 'cases-runner')[1])
        (self.b / 'src/main.zig').write_text('changed\n')
        self.assertIn('shared build: miss', self.run_in(self.b)[1])
        self.assertEqual((self.b / 'zig-out/bin/kova').read_text(), 'kova from changed\n')
        self.assertEqual(len(self.builds()), 3)
        self.assertTrue(all(line.startswith('build install') for line in self.builds()))
        self.assertEqual(sorted(p.name for p in self.store.iterdir() if not p.name.startswith(('.', 'locks'))),
                         sorted([self.key(self.a), self.key(self.a, ('install', 'cases-runner')), self.key(self.b)]))

    def test_the_key_covers_dirty_files_options_toolchain_and_environment(self):
        base = self.key(self.a)
        self.assertEqual(self.key(self.b), base)  # the same sources in another place
        for path in ('compiler/src/main.kova', 'tools/test.py', 'README.md', 'tools/__pycache__/test.pyc'):
            (self.a / path).parent.mkdir(exist_ok=True)
            (self.a / path).write_text('not a Zig build input\n')
        self.assertEqual(self.key(self.a), base)  # a Python run's __pycache__ under tools/ too

        def differs(change, undo, **key):
            change()
            self.assertNotEqual(self.key(self.a, **key), base)
            undo()
            self.assertEqual(self.key(self.a), base)

        main = self.a / 'src/main.zig'
        differs(lambda: main.write_text('dirty\n'), lambda: main.write_text('main\n'))
        differs(lambda: main.chmod(0o755), lambda: main.chmod(0o644))
        for path in ('src/new.zig', 'lib/std/x.ignored', 'docs/new.md', 'tools/new.zig', 'vendor/aro/.hidden',
                     'build.zig.zon'):
            differs(lambda: (self.a / path).write_text('new\n'), (self.a / path).unlink)
        differs(lambda: (self.a / 'src/empty').mkdir(), (self.a / 'src/empty').rmdir)
        differs(lambda: main.unlink(), lambda: main.write_text('main\n'))
        self.assertNotEqual(self.key(self.a, args=('install', '-Dverify-lowered=true')), base)
        self.assertNotEqual(self.key(self.a, args=('install', 'cases-runner')), base)
        self.assertNotEqual(self.key(self.a, env=self.env | {'KOVA_CACHE': '0'}), base)
        self.assertNotEqual(self.key(self.a, env=self.env | {'ZIG_LIB_DIR': '/elsewhere'}), base)
        version = self.tmp / 'version'
        differs(lambda: version.write_text('0.17.2\n'), lambda: version.write_text('0.17.1\n'))
        # A file of the toolchain replaced in place, with the same size and text.
        std = self.tmp / 'ziglib/std.zig'
        std.unlink()
        std.write_text('std\n')
        self.assertNotEqual(self.key(self.a), base)

    def test_checkouts_missing_one_key_at_once_build_it_once(self):
        env = self.env | {'FAKE_SLEEP': '2'}
        tool = Path(shared_build.__file__)
        runs = [subprocess.Popen([sys.executable, '-B', tool, '--root', root, '--store', self.store,
                                  'zig', 'build', 'install'], env=env, stdout=subprocess.PIPE, text=True)
                for root in (self.a, self.b)]
        outs = [run.communicate()[0] for run in runs]
        self.assertEqual([run.returncode for run in runs], [0, 0])
        self.assertEqual(len(self.builds()), 1)
        self.assertEqual(sorted(re.search(r'shared build: (hit|miss)', out)[1] for out in outs), ['hit', 'miss'])
        self.assertTrue(any('waiting for another build' in out for out in outs))
        for root in (self.a, self.b):
            self.assertEqual((root / 'zig-out/bin/kova').read_text(), 'kova from main\n')

    def test_a_failed_or_raced_build_stores_nothing(self):
        self.env['FAKE_FAIL'] = '1'
        self.assertEqual(self.run_in(self.a)[0], 3)
        self.assertEqual(list(self.store.glob('[0-9a-f]*')) + list(self.store.glob('stage-*')), [])
        self.assertFalse((self.a / 'zig-out').exists())
        del self.env['FAKE_FAIL']
        self.env['FAKE_TOUCH'] = str(self.a / 'src/main.zig')
        status, out = self.run_in(self.a)
        self.assertEqual(status, 0)
        self.assertIn('inputs changed during the build, not stored', out)
        self.assertEqual(list(self.store.glob('[0-9a-f]*')) + list(self.store.glob('stage-*')), [])
        self.assertTrue((self.a / 'zig-out/bin/kova').is_file())

    def test_the_store_keeps_the_installs_used_last(self):
        self.run_in(self.a)
        used = self.key(self.a)
        for i in range(shared_build.KEEP + 1):
            entry = self.store / f'{i:064x}'
            entry.mkdir()
            os.utime(entry, (time.time() - 100 + i, time.time() - 100 + i))
        stopped = self.store / f'stage-{1:064x}'
        stopped.mkdir()
        os.utime(self.store / used, (0, 0))
        shared_build.prune(self.store, used)
        kept = sorted(p.name for p in self.store.glob('[0-9a-f]*'))
        self.assertEqual(kept, sorted([used, *(f'{i:064x}' for i in range(2, shared_build.KEEP + 1))]))
        self.assertFalse(stopped.exists())

    def test_an_install_goes_where_asked(self):
        into = self.tmp / 'release'
        with redirect_stdout(io.StringIO()):
            self.assertEqual(shared_build.run(['zig', 'build', 'install'], self.a, self.store, self.env, into), 0)
        self.assertEqual((into / 'bin/kova').read_text(), 'kova from main\n')
        self.assertEqual((into / 'bin/kova-runtime/commit').read_text(), self.head(self.a))
        self.assertFalse((self.a / 'zig-out').exists())

    def test_the_command_names_no_prefix(self):
        for args in (['--prefix', 'x'], ['-p', 'x'], ['--prefix=x']):
            with self.assertRaisesRegex(ValueError, 'prefix'):
                self.run_in(self.a, *args)


class BuildInputsTest(unittest.TestCase):
    def test_reference_keeps_a_fourth_unknown_os_binding_for_the_pack_checker(self):
        root = shared_build.ROOT / 'lib/std'
        files = {name: (root / name.decode()).read_bytes()
                 for name in (b'os/os.kova', b'ptr/mmap.kova', b'API.txt')}
        unknown = b'pub fn unknown_fourth(_: i32) {\n    panic("the compiler writes this body")\n}\n'
        os = b'os/os.kova'
        files[os] = files[os].replace(b'pub fn mapped_bytes', unknown + b'pub fn mapped_bytes')
        before = re.findall(rb'^pub fn (\w+)', files[os], re.M)
        zig_reference.filter_std(files)
        self.assertIn(unknown, files[os])
        self.assertEqual(re.findall(rb'^pub fn (\w+)', files[os], re.M),
                         [n for n in before if n.decode() not in zig_reference.MMAP_BINDINGS])
        self.assertNotIn(b'ptr/mmap.kova', files)
        self.assertNotIn(b'Mmap', files[b'API.txt'])

    def test_reference_std_stays_formatted(self):
        root = shared_build.ROOT / 'lib/std'
        files = {name: (root / name.decode()).read_bytes()
                 for name in (b'os/os.kova', b'ptr/mmap.kova', b'API.txt')}
        blocks = files[b'os/os.kova'].replace(b'import std::ptr\n', b'').split(b'\n\n')
        kept = [b for b in blocks if not re.search(rb'^pub fn (file_map|mapped_bytes|file_unmap)\(', b, re.M)]
        zig_reference.filter_std(files)
        self.assertEqual(len(blocks) - len(kept), 3)
        self.assertEqual(files[b'os/os.kova'], b'\n\n'.join(kept))

    @unittest.skipUnless((shared_build.ROOT / 'build.zig').is_file(), 'no frozen compiler')
    def test_every_path_the_build_names_is_an_input_or_read_only_by_other_steps(self):
        root = shared_build.ROOT
        tops = {p.split('/')[0] for p in subprocess.check_output(['git', 'ls-files'], cwd=root, text=True).split()}
        inputs = {top: pattern for top, pattern in shared_build.INPUTS}
        for name in ('build.zig', 'build_runtime.zig'):
            for path in set(re.findall(r'"((?:[^"\\\n]|\\.)*)"', (root / name).read_text())):
                top = path.split('/')[0]
                if top in tops and path not in NOT_INSTALL:
                    with self.subTest(file=name, path=path):
                        self.assertIn(top, inputs)
                        self.assertTrue(Path(path).match(inputs[top]) or inputs[top] == '*')

    def test_is_input_names_the_paths_the_key_reads(self):
        for path in ('build.zig', 'src/main.zig', 'lib/std/list.kova', 'docs/guide.md', 'vendor/aro/aro.zig',
                     'tools/static_archive.zig'):
            self.assertTrue(shared_build.is_input(path), path)
        for path in ('compiler/src/main.kova', 'tools/test.py', 'build.zig.zon.orig', 'srcx/a.zig', 'README.md'):
            self.assertFalse(shared_build.is_input(path), path)

    @unittest.skipUnless((shared_build.ROOT / 'build.zig').is_file(), 'no frozen compiler')
    def test_the_commit_script_is_build_zigs(self):
        script = (shared_build.ROOT / 'build.zig').read_text().split('fn installCommit', 1)[1]
        lines = re.findall(r'^\s*\\\\(.*)$', script.split('});', 1)[0], re.M)
        self.assertEqual(''.join(line + '\n' for line in lines), shared_build.COMMIT_SCRIPT)


if __name__ == '__main__':
    unittest.main()
