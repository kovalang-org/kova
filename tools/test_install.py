"""install.sh: installs, updates and refuses, from fake archives served as file:// URLs. A version is published
once, at a path no later run writes to; only the link in the bin directory moves."""

import hashlib
import io
import os
import platform
import shutil
import subprocess
import tarfile
import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / 'install.sh'
TARGET = {('Linux', 'x86_64'): 'linux-x86_64', ('Linux', 'aarch64'): 'linux-arm64',
          ('Darwin', 'arm64'): 'macos-arm64'}.get((platform.system(), platform.machine()))


# Prints its version; `hold` prints what is beside it now and again once standard input ends.
KOVA = """#!/bin/sh
here=$(dirname "$(readlink "$0" || echo "$0")")
case ${{1-}} in
hold) cat "$here/kova-runtime/commit"; read -r _; cat "$here/kova-runtime/commit" ;;
verify) {verify} ;;
*) echo "kova {version} (commit 0123456789ab)" ;;
esac
"""


def fake_archive(version, verify='exit 0'):
    """An archive like the release's, whose `kova` is a shell script."""
    top = f'kova-{TARGET}'
    packed = io.BytesIO()
    with tarfile.open(fileobj=packed, mode='w:gz') as tar:
        for name, data, mode in ((f'{top}/kova', KOVA.format(version=version, verify=verify), 0o755),
                                 (f'{top}/kova-runtime/commit', f'commit of {version}\n', 0o644)):
            entry = tarfile.TarInfo(name)
            entry.size, entry.mode = len(data), mode
            tar.addfile(entry, io.BytesIO(data.encode()))
    return packed.getvalue()


def files(root):
    """Each path under `root` with what shows a write to it: its inode, times, mode and bytes."""
    def state(path):
        st = path.lstat()
        return st.st_ino, st.st_mtime_ns, st.st_ctime_ns, st.st_mode, path.read_bytes() if path.is_file() else None
    return {path: state(path) for path in [root, *root.rglob('*')]}


@unittest.skipUnless(TARGET, 'install.sh supports only Linux and Apple-silicon macOS')
@unittest.skipUnless(shutil.which('curl') or shutil.which('wget'), 'install.sh downloads with curl or wget')
class Install(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.home = self.root / 'my home'
        self.home.mkdir()
        self.link = self.home / '.local/bin/kova'
        self.versions = self.home / '.kova/versions'

    def publish(self, version, sums=None, **archive):
        dist = self.root / version
        dist.mkdir(exist_ok=True)
        data = fake_archive(version, **archive)
        (dist / f'kova-{TARGET}.tar.gz').write_bytes(data)
        digest = sums or hashlib.sha256(data).hexdigest()
        (dist / 'SHA256SUMS').write_text(f'{digest}  kova-{TARGET}.tar.gz\n')
        return dist

    def install(self, dist, cwd=None, **env):
        env = {'HOME': str(self.home), 'PATH': os.environ['PATH'], 'KOVA_DOWNLOAD_URL': dist.as_uri(), **env}
        return subprocess.run(['sh', str(SCRIPT)], env=env, cwd=cwd, capture_output=True, text=True)

    def installed(self, dist, **env):
        """Installs `dist`; the directory the link then names."""
        run = self.install(dist, **env)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.output = run.stdout
        return Path(os.readlink(self.link)).parent

    def kova(self):
        return subprocess.run([str(self.link)], capture_output=True, text=True, check=True).stdout.split(' (')[0]

    def tidy(self):
        """Nothing half-made is left."""
        return not [*self.versions.glob('.*'), *self.link.parent.glob('.*')]

    def fake_tool(self, name, script):
        tools = self.root / 'tools'
        tools.mkdir(exist_ok=True)
        (tools / name).write_text(f'#!/bin/sh\n{script}\n')
        (tools / name).chmod(0o755)
        return f'{tools}:{os.environ["PATH"]}'

    def test_installs(self):
        first = self.installed(self.publish('0.2.0'))
        self.assertIn('Installed kova 0.2.0', self.output)
        self.assertNotIn('Other installs', self.output)
        self.assertEqual(self.kova(), 'kova 0.2.0')
        self.assertEqual(first.parent, self.versions.resolve())
        self.assertEqual(first.stat().st_mode & 0o777, 0o755)  # another user's too, where root installs
        self.assertTrue(self.tidy())

    def test_an_update_leaves_a_running_command_its_files(self):
        first = self.installed(self.publish('0.2.0'))
        before = files(first)
        with subprocess.Popen([str(self.link), 'hold'], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as run:
            self.assertEqual(run.stdout.readline(), 'commit of 0.2.0\n')
            second = self.installed(self.publish('0.3.0'))
            self.assertEqual(self.kova(), 'kova 0.3.0')
            self.assertEqual(run.communicate('\n')[0], 'commit of 0.2.0\n')
        self.assertNotEqual(first, second)
        self.assertEqual(files(first), before)
        self.assertIn(f'you can delete:\n  {first}\n', self.output)
        # Going back links the version kept.
        self.assertEqual(self.installed(self.publish('0.2.0')), first)
        self.assertEqual(files(first), before)
        self.assertTrue(self.tidy())

    def test_the_link_is_replaced_in_one_step(self):
        self.installed(self.publish('0.2.0'))
        seen = self.root / 'seen'
        real = shutil.which('mv')
        # What the link names just before and just after each rename: a gap would print nothing.
        path = self.fake_tool('mv', f'readlink "{self.link}" >>{seen}; {real} "$@"; readlink "{self.link}" >>{seen}')
        path = self.fake_tool('rm', f'case "$*" in *"{self.link}"*) exit 1 ;; esac; exec {shutil.which("rm")} "$@"')
        self.installed(self.publish('0.3.0'), PATH=path)
        versions = [Path(line).parent.name.rpartition('.')[0] for line in seen.read_text().splitlines()]
        self.assertEqual(versions, ['0.2.0', '0.2.0', '0.2.0', '0.3.0'])

    def test_a_reinstall_reuses_a_good_copy_and_never_repairs_in_place(self):
        dist = self.publish('0.2.0')
        first = self.installed(dist)
        before = files(first)
        self.assertEqual(self.installed(dist), first)
        self.assertEqual(files(first), before)
        self.assertEqual(list(self.versions.iterdir()), [self.versions / first.name])
        (first / 'kova-runtime/commit').write_text('damaged')
        before = files(first)
        second = self.installed(dist)
        self.assertNotEqual(first, second)
        self.assertEqual((second / 'kova-runtime/commit').read_text(), 'commit of 0.2.0\n')
        self.assertEqual(files(first), before)

    def test_updates_the_first_installers_layout(self):
        # 0.1.0's installer put the archive's files in ~/.kova itself. Its `kova` has no `verify`.
        old = self.home / '.kova'
        dist = self.publish('0.1.0', verify='exit 2')
        with tarfile.open(dist / f'kova-{TARGET}.tar.gz') as tar:
            tar.extractall(self.root / 'unpacked', filter='data')
        (self.root / f'unpacked/kova-{TARGET}').rename(old)
        self.link.parent.mkdir(parents=True)
        self.link.symlink_to(old / 'kova')
        before = files(old / 'kova') | files(old / 'kova-runtime')
        new = self.installed(self.publish('0.2.0'))
        self.assertEqual(self.kova(), 'kova 0.2.0')
        self.assertEqual(files(old / 'kova') | files(old / 'kova-runtime'), before)
        self.assertIn(f'  {old.resolve()}/kova\n  {old.resolve()}/kova-runtime\n', self.output)
        self.assertNotIn(f'  {new}', self.output)
        self.assertNotEqual(self.installed(dist), old)
        self.assertEqual(self.kova(), 'kova 0.1.0')

    def test_an_interrupted_install_changes_nothing(self):
        first = self.installed(self.publish('0.2.0'))
        before = files(first)
        dist = self.publish('0.3.0')
        for tool, signal in (('tar', 'INT'), ('tar', 'HUP'), ('mv', 'TERM')):
            with self.subTest(tool=tool, signal=signal):
                path = self.fake_tool(tool, f'kill -{signal} $PPID')
                self.assertEqual(self.install(dist, PATH=path).returncode, 130)
                (self.root / 'tools' / tool).unlink()
                self.assertEqual(self.kova(), 'kova 0.2.0')
                self.assertEqual(files(first), before)
                self.assertTrue(self.tidy())
        # Killed outright, it can't clean up; the next run isn't held up by what is left.
        path = self.fake_tool('tar', 'kill -KILL $PPID')
        self.assertNotEqual(self.install(dist, PATH=path).returncode, 0)
        self.assertEqual(self.kova(), 'kova 0.2.0')
        self.installed(dist)
        self.assertEqual(self.kova(), 'kova 0.3.0')
        # Once no install can still be using what it left, a run deletes it.
        left, = self.versions.glob('.install.*')
        os.utime(left, (0, 0))
        self.installed(dist)
        self.assertTrue(self.tidy())

    def test_installs_at_once_each_finish(self):
        dists = [self.publish(version) for version in ('0.2.0', '0.3.0', '0.2.0', '0.3.0')]
        with ThreadPoolExecutor() as pool:
            for run in pool.map(self.install, dists):
                self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn(self.kova(), ('kova 0.2.0', 'kova 0.3.0'))
        self.assertTrue(self.tidy())

    def test_what_it_didnt_make_is_kept(self):
        dist = self.publish('0.2.0')
        self.link.parent.mkdir(parents=True)
        self.link.write_text('mine')
        run = self.install(dist)
        self.assertEqual(run.returncode, 1)
        self.assertIn('move it away or set KOVA_BIN_DIR', run.stderr)
        self.assertEqual(self.link.read_text(), 'mine')
        # Another tool's link is replaced, and named so that it can be put back.
        self.link.unlink()
        self.link.symlink_to('/opt/other/kova')
        self.installed(dist)
        self.assertIn('which was a link to /opt/other/kova\n', self.output)
        # A directory with other things in it: none is called an old install.
        shared = self.root / 'shared'
        (shared / 'versions/node').mkdir(parents=True)
        (shared / 'kova').mkdir()
        self.installed(dist, KOVA_INSTALL=str(shared))
        self.assertNotIn('Other installs', self.output)

    def test_relative_directories(self):
        run = self.install(self.publish('0.2.0'), cwd=self.root, CDPATH=str(self.root), KOVA_INSTALL='here', KOVA_BIN_DIR='bin')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(Path(os.readlink(self.root / 'bin/kova')).parents[2], (self.root / 'here').resolve())

    def test_a_download_that_fails_its_checks_installs_nothing(self):
        for want, archive in (('SHA-256 is', {'sums': '0' * 64}), ('is damaged', {'verify': 'exit 1'})):
            with self.subTest(want=want):
                run = self.install(self.publish('0.2.0', **archive))
                self.assertNotEqual(run.returncode, 0)
                self.assertIn(want, run.stderr)
                self.assertEqual(list(self.versions.iterdir()), [])
                self.assertFalse(self.link.exists())

    @unittest.skipIf(os.geteuid() == 0, 'root writes anywhere')
    def test_a_directory_it_cant_write_names_the_setting(self):
        dist = self.publish('0.2.0')
        shut = self.root / 'shut'
        shut.mkdir(mode=0o555)
        for setting in ('KOVA_INSTALL', 'KOVA_BIN_DIR'):
            for path in (shut, shut / 'missing'):
                with self.subTest(setting=setting, path=path):
                    run = self.install(dist, **{setting: str(path)})
                    self.assertEqual(run.returncode, 1)
                    self.assertIn(f"can't write to {path}", run.stderr)
                    self.assertIn(f'set {setting} to a directory that is', run.stderr)
                    self.assertFalse(self.link.exists())

    def test_a_bin_dir_with_an_install_is_refused(self):
        first = self.installed(self.publish('0.2.0'))
        before = files(first)
        run = self.install(self.publish('0.3.0'), KOVA_BIN_DIR=str(first))
        self.assertEqual(run.returncode, 1)
        self.assertIn('set KOVA_BIN_DIR', run.stderr)
        self.assertEqual(files(first), before)

    def test_a_bin_dir_off_the_path_is_named(self):
        run = self.install(self.publish('0.2.0'), PATH='/usr/bin:/bin')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn("isn't on your PATH", run.stdout)


if __name__ == '__main__':
    unittest.main()
