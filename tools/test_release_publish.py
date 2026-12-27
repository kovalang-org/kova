"""release/publish.py: what the release workflow's publish step makes, and which drafts it deletes first."""

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parent / 'release/publish.py'
spec = importlib.util.spec_from_file_location('release_publish', SCRIPT)
release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(release)
# A stand-in gh: logs its arguments, one JSON list a line, answers the listing of drafts with $DRAFTS, and makes
# every call fail when $FAIL is a word of it.
GH = '''#!/usr/bin/env python3
import json, os, sys
with open(os.environ['GH_LOG'], 'a') as log:
    log.write(json.dumps(sys.argv[1:]) + '\\n')
if os.environ.get('FAIL') in sys.argv:
    sys.exit(1)
if sys.argv[1:3] == ['api', '--paginate']:
    print(os.environ['DRAFTS'], end='')
elif sys.argv[1] == 'release':
    print('https://github.example/releases/tag/' + sys.argv[3])
'''


class IsLatest(unittest.TestCase):
    def test_first_release(self):
        self.assertTrue(release.is_latest('0.1.0', []))

    def test_compared_as_versions_not_text(self):
        self.assertTrue(release.is_latest('0.10.0', ['v0.9.0', 'v0.2.0']))
        self.assertFalse(release.is_latest('0.9.1', ['v0.10.0', 'v0.9.0']))
        self.assertFalse(release.is_latest('1.9.9', ['v2.0.0']))
        self.assertTrue(release.is_latest('2.0.0', ['v1.99.99']))

    def test_a_rerun_of_its_own_version(self):
        self.assertTrue(release.is_latest('0.3.0', ['v0.2.0', 'v0.3.0']))

    def test_a_pre_release_is_never_latest(self):
        self.assertFalse(release.is_latest('0.3.0-rc.1', []))
        self.assertFalse(release.is_latest('0.3.0-rc.1', ['v0.2.0']))

    def test_pre_release_tags_and_other_tags_do_not_count(self):
        self.assertTrue(release.is_latest('0.2.1', ['v0.2.0', 'v0.3.0-rc.1', 'v9', 'vnext', 'x1.0.0', 'v1.0']))

    def test_build_metadata_is_ignored(self):
        self.assertTrue(release.is_latest('0.3.0+abc', ['v0.2.0+zzz']))
        self.assertFalse(release.is_latest('0.3.0+abc', ['v0.4.0+1']))

    def test_a_version_that_is_not_one_is_an_error(self):
        with self.assertRaises(ValueError):
            release.is_latest('0.3', [])


class Create(unittest.TestCase):
    def args(self, version, publish, tags=()):
        return release.create_args(version, ['dist/a.tar.gz', 'dist/SHA256SUMS'], 'o/r', 'abc', publish, tags)

    def flags(self, args):
        return [a for a in args if a.startswith('--') and a not in {'--repo', '--target', '--title', '--notes-file'}]

    def test_a_draft(self):
        args = self.args('0.3.0', False)
        self.assertEqual(args[:9], ['release', 'create', 'v0.3.0', 'dist/a.tar.gz', 'dist/SHA256SUMS', '--repo', 'o/r',
                                    '--target', 'abc'])
        self.assertEqual(self.flags(args), ['--draft'])
        self.assertEqual(args[args.index('--title') + 1], 'Kova 0.3.0')

    def test_a_final_version_published(self):
        self.assertEqual(self.flags(self.args('0.3.0', True, ['v0.2.0'])), ['--latest=true'])
        self.assertEqual(self.flags(self.args('0.3.0', True, ['v0.4.0'])), ['--latest=false'])

    def test_a_pre_release_is_one_on_github_too(self):
        self.assertEqual(self.flags(self.args('0.3.0-rc.1', True)), ['--latest=false', '--prerelease'])
        self.assertEqual(self.flags(self.args('0.3.0-rc.1', False)), ['--draft', '--prerelease'])

    def test_build_metadata_with_a_hyphen_is_no_pre_release(self):
        self.assertEqual(self.flags(self.args('0.3.0+ci-7', True)), ['--latest=true'])

    def test_a_version_that_is_not_one_is_an_error(self):
        with self.assertRaises(ValueError):
            self.args('0.3', False)


class Drafts(unittest.TestCase):
    def test_only_the_versions_own_drafts(self):
        listing = '11\tv0.3.0\n12\tv0.3.0-rc.1\n13\tv0.3.0\n14\tv0.3.00\n15\tuntitled\n'
        self.assertEqual(release.drafts(listing, 'v0.3.0'), ['11', '13'])
        self.assertEqual(release.drafts('', 'v0.3.0'), [])


class FromOrigin(unittest.TestCase):
    """The script as the workflow runs it: in a clone, against origin's tags, with a stand-in gh."""

    def run_script(self, tags, version, lose_origin=False, publish=True, drafts='', fail=None, notes='Release text',
                   manifest=None):
        with tempfile.TemporaryDirectory() as scratch:
            bin_dir, log = Path(scratch, 'bin'), Path(scratch, 'gh.log')
            bin_dir.mkdir()
            (bin_dir / 'gh').write_text(GH)
            (bin_dir / 'gh').chmod(0o755)
            env = dict(os.environ, PATH=f'{bin_dir}{os.pathsep}{os.environ["PATH"]}', GH_LOG=str(log),
                       GITHUB_REPOSITORY='o/r', PUBLISH=str(publish).lower(), DRAFTS=drafts,
                       FAIL=fail or '')
            origin, clone = Path(scratch, 'origin'), Path(scratch, 'clone')
            git = ['git', '-c', 'user.name=t', '-c', 'user.email=t@t', '-c', 'init.defaultBranch=main']
            subprocess.run([*git, 'init', '-q', str(origin)], check=True)
            (origin / 'kova.toml').write_text(f'version = "{manifest or version}"\n')
            subprocess.run([*git, '-C', str(origin), 'add', 'kova.toml'], check=True)
            subprocess.run([*git, '-C', str(origin), 'commit', '-qm', 'x'], check=True)
            env['GITHUB_SHA'] = subprocess.check_output([*git, '-C', str(origin), 'rev-parse', 'HEAD'], text=True).strip()
            for tag in tags:  # an annotated tag too, whose peeled `^{}` line ls-remote prints without --refs
                subprocess.run([*git, '-C', str(origin), 'tag', '-a', '-m', tag, tag], check=True)
            subprocess.run([*git, 'clone', '-q', str(origin), str(clone)], check=True)
            folder = clone / 'tools/release/notes'
            folder.mkdir(parents=True)
            (folder / 'v0.1.0.md').write_text('Older release')
            if notes is not None:
                (folder / f'v{version}.md').write_text(notes)
            if lose_origin:
                shutil.rmtree(origin)
            run = subprocess.run([sys.executable, '-B', str(SCRIPT), version, 'dist/a.tar.gz'], cwd=clone,
                                 capture_output=True, text=True, env=env)
            calls = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
            return run, calls

    def created(self, calls):
        return [call for call in calls if call[:2] == ['release', 'create']]

    def test_answers_from_origin_tags(self):
        run, calls = self.run_script(['v0.9.0', 'v0.10.0'], '0.9.1')
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertIn('--latest=false', self.created(calls)[0])
        run, calls = self.run_script(['v0.9.0', 'other'], '0.10.0')
        self.assertIn('--latest=true', self.created(calls)[0])

    def test_deletes_the_versions_drafts_then_creates(self):
        for publish in (True, False):
            with self.subTest(publish=publish):
                run, calls = self.run_script([], '0.2.0', publish=publish, drafts='7\tv0.2.0\n8\tv0.1.0\n9\tv0.2.0\n')
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertEqual(calls[0][:3], ['api', '--paginate', 'repos/o/r/releases?per_page=100'])
                self.assertEqual(calls[1:3], [['api', '--method', 'DELETE', 'repos/o/r/releases/7'],
                                              ['api', '--method', 'DELETE', 'repos/o/r/releases/9']])
                self.assertEqual(len(calls), 4)
                self.assertEqual(calls[3][:3], ['release', 'create', 'v0.2.0'])
                self.assertIn('--draft' if not publish else '--latest=true', calls[3])
                self.assertIn('releases/tag/v0.2.0', run.stdout)
                self.assertEqual(calls[3][-2:], ['--notes-file', 'tools/release/notes/v0.2.0.md'])

    def test_wrong_tag_leaves_existing_drafts_alone(self):
        run, calls = self.run_script([], '0.2.0', manifest='0.2.1', drafts='7\tv0.2.0\n')
        self.assertNotEqual(run.returncode, 0)
        self.assertIn('kova.toml', run.stderr)
        self.assertEqual(calls, [])

    def test_stale_or_empty_notes_leave_existing_drafts_alone(self):
        for notes in (None, '  \n'):
            with self.subTest(notes=notes):
                run, calls = self.run_script([], '0.2.0', drafts='7\tv0.2.0\n', notes=notes)
                self.assertNotEqual(run.returncode, 0)
                self.assertIn('tools/release/notes/v0.2.0.md', run.stderr)
                self.assertEqual(calls, [])

    def test_a_failed_listing_or_deletion_creates_nothing(self):
        for fail in ('--paginate', 'DELETE'):
            with self.subTest(fail=fail):
                run, calls = self.run_script([], '0.2.0', drafts='7\tv0.2.0\n', fail=fail)
                self.assertNotEqual(run.returncode, 0)
                self.assertEqual(self.created(calls), [])

    def test_an_unreadable_origin_fails(self):
        # A clone whose origin is gone: unlike a directory outside any clone, git can't find some other repository
        # around it (a temporary directory may sit inside one) and answer from that one's origin.
        run, calls = self.run_script(['v0.1.0'], '0.1.0', lose_origin=True)
        self.assertNotEqual(run.returncode, 0)
        self.assertEqual(calls, [])


if __name__ == '__main__':
    unittest.main()
