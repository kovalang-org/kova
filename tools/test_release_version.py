"""Exercise release decisions only in a disposable clone with a local origin."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

from release import version


class ReleaseVersion(unittest.TestCase):
    def setUp(self):
        tmp = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.root = tmp / 'checkout'
        self.origin = tmp / 'origin'
        self.env = {k: v for k, v in os.environ.items() if not k.startswith('GIT_') and k != 'GITHUB_SHA'}
        self.env.update(GIT_ALLOW_PROTOCOL='file', GIT_CONFIG_GLOBAL=os.devnull)
        self.git('init', '-q', self.origin, cwd=tmp)
        self.git('clone', '-q', self.origin, self.root, cwd=tmp)
        scripts = self.root / 'tools/release'
        scripts.mkdir(parents=True)
        for name in ('version.sh', 'version.py'):
            shutil.copy(Path(__file__).parent / 'release' / name, scripts)
        self.before = self.revision('1.2.3')

    def git(self, *args, cwd=None):
        return subprocess.run(['git', *args], cwd=cwd or self.root, env=self.env,
                              capture_output=True, text=True, check=True).stdout.strip()

    def commit(self):
        self.git('add', '-A')
        self.git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'fixture')
        return self.git('rev-parse', 'HEAD')

    def revision(self, number):
        (self.root / version.PACKAGE).write_text(f'version = "{number}"\n')
        return self.commit()

    def decide(self, expected=None):
        result = subprocess.run(['sh', 'tools/release/version.sh'], cwd=self.root,
                                env=self.env, capture_output=True, text=True)
        if expected is None:
            self.assertNotEqual(result.returncode, 0, result.stdout)
            self.assertNotIn('release=true', result.stdout)
        else:
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, expected)

    def test_new_version(self):
        self.decide('version=1.2.3\nrelease=true\n')
        self.git('remote', 'set-url', 'origin', str(self.root / 'missing'))
        self.decide()

    def test_version_of_a_commit(self):
        self.revision('1.2.4')
        result = subprocess.run([sys.executable, 'tools/release/version.py', self.before], cwd=self.root,
                                env=self.env, capture_output=True, text=True, check=True)
        self.assertEqual(result.stdout, '1.2.3\n')

    def test_wrong_workflow_commit(self):
        self.env['GITHUB_SHA'] = self.before
        self.revision('1.2.4')
        self.decide()

    def test_existing_tag(self):
        # Simulate a successful exact lookup without creating a tag.
        git = self.root.parent / 'git'
        git.write_text('#!/bin/sh\nif [ "$1" = ls-remote ]; then\n'
                       '  [ "$*" = "ls-remote --exit-code --tags origin refs/tags/v1.2.3" ]\n'
                       '  exit $?\nfi\nexec "$REAL_GIT" "$@"\n')
        self.env.update(REAL_GIT=shutil.which('git'), PATH=f'{git.parent}:{os.environ["PATH"]}')
        git.chmod(0o755)
        self.decide('version=1.2.3\nrelease=false\n')

    def test_missing_and_malformed_versions(self):
        package = self.root / version.PACKAGE
        for content in (None, '', 'version = "1.2.3"\n' * 2, 'version = 1\n', 'version = "1.2"\n'):
            with self.subTest(content=content):
                if content is None:
                    package.unlink()
                else:
                    package.write_text(content)
                self.commit()
                self.decide()

    def test_metadata_drift(self):
        package = self.root / version.PACKAGE
        package.write_text(package.read_text() + '\n')
        self.decide()
        self.git('add', package)
        self.git('restore', '--source', 'HEAD', package)
        self.decide()  # Only the index differs from HEAD.

    def test_complete_stamp_and_exact_display(self):
        stamp = self.root / 'bin/kova-runtime/commit'
        stamp.parent.mkdir(parents=True)
        binary = self.root / 'bin/kova'
        number, sha = '1.2.3', self.before
        binary.write_text(f'#!/bin/sh\necho "kova {number} (commit {sha[:12]})"\n')
        binary.chmod(0o755)
        with self.assertRaises(FileNotFoundError):
            version.check_install(self.root, number, sha)
        for wrong in (sha[:12], sha + '\nmodified', sha[:12] + '0' * 28):
            stamp.write_text(wrong + '\n')
            with self.assertRaises(ValueError):
                version.check_install(self.root, number, sha)
        stamp.write_text(sha + '\n')
        version.check_install(self.root, number, sha)
        with self.assertRaises(ValueError):
            version.check_install(self.root, '1.2.4', sha)
        script = binary.read_text()
        for wrong in (sha[:13], f'{int(sha[:12], 16) ^ 1:012x}'):
            binary.write_text(script.replace(sha[:12], wrong))
            with self.assertRaises(ValueError):
                version.check_install(self.root, number, sha)
