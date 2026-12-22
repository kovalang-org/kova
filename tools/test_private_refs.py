"""Tests for public-reference detection, including generated and compressed files."""

import contextlib
import gzip
import io
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

import private_refs as refs


class PrivateReferences(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        subprocess.run(['git', 'init', '-q', self.root], check=True)

    def write(self, path, text, *, add=True):
        file = self.root / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)
        if add:
            subprocess.run(['git', 'add', '--', path], check=True, cwd=self.root)

    def test_private_citation_fails_in_each_area(self):
        for path in ('README.md', 'lib/std/net/net.kova', 'lib/runtime/net.c', 'docs/net.md',
                     'src/checker/check.zig', 'src/lower/calls.zig', 'src/native/main.zig',
                     'tools/a.py', 'tests/probes/demo/readme.md', 'tests/cases/demo/expected.txt',
                     'design/net.md', 'bench/README.md'):
            with self.subTest(path=path):
                self.write(path, '// Clean\n// See ' + 'T' + '123-a\n')
                out = io.StringIO()
                with patch.object(refs, 'ROOT', self.root), contextlib.redirect_stdout(out):
                    self.assertEqual(refs.main([]), 0)
                    self.assertEqual(refs.main(['--strict']), 1)
                self.assertIn(f'{path}:2: task ID:', out.getvalue())

    def test_strict_audience_includes_embeds_and_compiler_prose(self):
        reference = 'desig' + 'n/locks.md'
        self.write('src/driver/help.zig', 'const words = @embedFile (\n    "help.txt"\n);\n'
                   '// The text from @embedFile("not-embedded.txt") stays internal.\n'
                   f'// See {reference} in the source tree.\n'
                   f'const help = "For details, see {reference}";\n')
        self.write('compiler/src/help.kova', f'// See {reference}.\nlet help: String = "For details, see {reference}"\n'
                   'let from: String = "zig:core/build.zig:fragments: no such lane"\n')
        self.write('compiler/src/help.test.kova', f'let help: String = "For details, see {reference}"\n')
        for path in ('docs/net.md', 'lib/std/net/net.kova', 'lib/runtime/net.c', 'src/driver/help.txt',
                     'src/driver/not-embedded.txt', 'tools/readme.md', 'tests/probes/readme.md'):
            self.write(path, reference)
        self.assertEqual({(path, line, rule) for path, line, rule, _ in refs.scan(self.root)}, {
            (path, 1, 'design path') for path in ('docs/net.md', 'lib/std/net/net.kova',
                                                 'lib/runtime/net.c', 'src/driver/help.txt')
        } | {('src/driver/help.zig', 6, 'design path'), ('compiler/src/help.kova', 2, 'design path')})

    def test_patterns_and_normal_uses(self):
        planted = ('D' '5', 'S' '155', 'B' '54', 'ap' 'e/task.md', 're' 'f/note.md',
                   'dryru' 'n/sample', 'spike' 's/sample', '/hom' 'e/ann', '/var/tm' 'p/job',
                   'an orchestrato' 'r', 'ask the fresh reviewe' 'r', 'pending the owne' 'r',
                   "the owner'" 's decision', 'Owner,' ' 2026-01-02', 'batc' 'h 11a',
                   'See: B' '54', '{D' '5}', '"ap' 'e"', "'dryru" "n'", '`spike' 's`')
        for sample in planted:
            with self.subTest(sample=sample):
                self.assertTrue(list(refs.matches(sample, refs.PRIVATE_SCAN)))
        for sample in ('Use the owner of this value', 'An SSH agent and a code reviewer',
                       'saved["ref"]', "\"grape\"", "'spikes in CPU use'", "'dry run'", '"spikes\' xyz',
                       'stage 2 of the parser', 'a batch of 11 tasks', 'shape/vector',
                       '0xD5, T123_value, x86_64', r'\u{D800}', 'sanitizer thread T0:',
                       'signed URLs for Amazon S' '3', 'bench/ap' 'e/rust/', '/hom' 'e/linuxbrew/.linuxbrew'):
            with self.subTest(sample=sample):
                self.assertEqual(list(refs.matches(sample, refs.PRIVATE_SCAN)), [])
        for sample in ('BRIE' 'F', 'questio' 'n 12', 'questio' 'ns 64a', 'tests/case' 's/err',
                       'src/cases/pool.zig', 'compiler/src/checker', 'See vendor/aro/builtin_headers.zig', 'see lib/' 'std'):
            with self.subTest(sample=sample):
                self.assertTrue(list(refs.matches(sample, refs.STD_SCAN)))
        self.assertEqual(list(refs.matches('sources = ["vendor/fold.c"]', refs.STD_SCAN)), [])

    def test_named_paths_and_what_a_named_zig_file_embeds(self):
        note = 'See ' + 'T' + '123'
        reference = 'desig' + 'n/locks.md'
        for path in ('a.md', 'b.md'):
            self.write(path, note)
        self.write('src/help.txt', reference)
        self.write('src/help.zig', 'const words = @embedFile("help.txt");\n')
        self.assertEqual(list(refs.scan(self.root, ['a.md'])), [('a.md', 1, 'task ID', note[4:])])
        embedded = [('src/help.txt', 1, 'design path', 'desig' 'n/')]
        self.assertEqual(list(refs.scan(self.root, ['src/help.zig'])), embedded)
        # A named file keeps the rules the whole tree gives it: embedded, it is public whole.
        self.assertEqual(list(refs.scan(self.root, ['src/help.txt'])), embedded)
        self.assertEqual(list(refs.scan(self.root, ['gone.md'])), [])
        out = io.StringIO()
        with patch.object(refs, 'ROOT', self.root), contextlib.redirect_stdout(out):
            self.assertEqual(refs.main(['--strict', '--', 'b.md']), 1)
        self.assertEqual(out.getvalue(), f'b.md:1: task ID: {note[4:]!r}\nprivate references: 1 hit(s) ((root)=1)\n')

    def test_only_tracked_files_and_only_named_exemptions(self):
        note = 'See ' + 'T' + '123'
        for path in ('vendor/lib/test.c', 'vendor/lib/src/readme.md', 'lib/std/math/musl/item.c',
                     'lib/std/password_kdf/monocypher/item.c', 'tools/difftest-expected.jsonl'):
            self.write(path, note)
        self.write('untracked.txt', note, add=False)
        self.write('benchmarks/item', 'clean')
        self.assertEqual(list(refs.scan(self.root)), [])
        self.write('benchmarks/item', note, add=False)
        self.assertEqual(list(refs.scan(self.root)), [('benchmarks/item', 1, 'task ID', note[4:])])

    def test_ported_program_is_its_own_vocabulary_but_its_readme_is_ours(self):
        note, port = 'See ' + 'T' + '123', 'bench/ap' + 'e/rust/'
        leak = '/' + 'home/x'
        self.write(port + 'src/task.rs', f'{note} in ' + 'ap' + 'e/tasks\n' + leak + '\n')
        self.write(port + 'framework/text.md', f'{note}\n{leak}\n')
        self.write('bench/ap' + 'e/kova/src/framework/framework.kova', f'{note}\n{leak}\n')
        self.write(port + 'README.md', note)
        # The original is skipped whole, its process words included; its README is ours.
        original = 'bench/ap' + 'e/go/'
        self.write(original + 'internal/board/build.go', f'{note}\n{leak}\n// the ' + 'orchestr' + 'ator\n')
        self.write(original + 'README.md', note)
        self.assertEqual(sorted(refs.scan(self.root)), [
            (original + 'README.md', 1, 'task ID', note[4:]),
            (port + 'README.md', 1, 'task ID', note[4:]), (port + 'src/task.rs', 2, 'absolute path', leak[:6])])

    def test_vendored_notes_patches_and_marked_edits_are_ours(self):
        note = 'See ' + 'T' + '123'
        for path in ('vendor/lib/README.md', 'vendor/lib/README.kova.md', 'vendor/lib/patches/fix.patch'):
            self.write(path, f'clean\n{note}\n')
        self.write('vendor/lib/src/a.c', f'/* upstream {note} */\n// Kova patch ({note[4:]}): keep\n')
        self.write('lib/std/math/musl/b.c', f'// kova_math_sin: {note}\n')
        self.assertEqual(sorted((path, line) for path, line, _, _ in refs.scan(self.root)), [
            ('vendor/lib/README.kova.md', 2), ('vendor/lib/README.md', 2), ('vendor/lib/patches/fix.patch', 2),
            ('vendor/lib/src/a.c', 2)])

    def test_strict_scans_decompressed_benchmark_receipts(self):
        path = 'bench/results/example.json.gz'
        receipt = self.root / path
        receipt.parent.mkdir(parents=True)
        receipt.write_bytes(gzip.compress('{\n  "note": "résumé"\n}\n'.encode('utf-8')))
        subprocess.run(['git', 'add', '--', path], check=True, cwd=self.root)
        self.assertEqual(list(refs.scan(self.root)), [])

        citation = 'T' + '123'
        receipt.write_bytes(gzip.compress(f'{{\n  "note": "résumé: {citation}"\n}}\n'.encode('utf-8')))
        out = io.StringIO()
        with patch.object(refs, 'ROOT', self.root), contextlib.redirect_stdout(out):
            self.assertEqual(refs.main(['--strict']), 1)
        self.assertEqual(out.getvalue(), f'{path}:2: task ID: {citation!r}\n'
                         'private references: 1 hit(s) (bench=1)\n')

    def test_a_receipt_names_the_ported_program_but_not_a_private_directory(self):
        name, path = 'ap' 'e', 'bench/results/swarm.json.gz'
        receipt = self.root / path
        receipt.parent.mkdir(parents=True)
        receipt.write_bytes(gzip.compress(
            f'{{\n "sizes": [\n  "{name}"\n ],\n "size": "{name}",\n "{name}": {{}},\n'
            f' "dir": "{name}/tasks", "other": "{name}" "dryru' f'n"\n}}\n'.encode()))
        subprocess.run(['git', 'add', '--', path], check=True, cwd=self.root)
        # The same quoted name outside a receipt is a directory.
        for other in ('bench/results/SWARM.md', 'bench/results/swarm.json', 'tools/swarm.py'):
            self.write(other, f'cwd = "{name}"\n')
        self.assertEqual(sorted(refs.scan(self.root)), [
            ('bench/results/SWARM.md', 1, 'quoted private directory', f'"{name}"'),
            ('bench/results/swarm.json', 1, 'quoted private directory', f'"{name}"'),
            (path, 7, 'private directory', name + '/'), (path, 7, 'quoted private directory', '"dryru' 'n"'),
            ('tools/swarm.py', 1, 'quoted private directory', f'"{name}"')])

    def test_batch_numbers_in_prose_are_not_type_names(self):
        identifier = 'B' + '33'
        path = 'src/example.zig'
        self.write(path, f'const x: {identifier} = undefined;\n'
                   f'// Batch: {identifier}\n'
                   f'const message = "Batch: {identifier}{{";\n')
        self.assertEqual(list(refs.scan(self.root)), [(path, 2, 'batch ID', identifier),
                                                     (path, 3, 'batch ID', identifier)])

    def test_private_notes_on_the_checker_are_references(self):
        self.write('src/a.kova', '// As decided (DECIDE' 'D 30).\n// Undecided, at sto' 'p 1823.\n// It must stop. 12 rows, unstop 5.\n')
        self.assertEqual(list(refs.scan(self.root)), [('src/a.kova', 1, 'checker note', 'DECIDE' 'D 30'),
                                                     ('src/a.kova', 2, 'checker note', 'sto' 'p 1823')])

    def test_only_the_root_pointer_block_is_exempt(self):
        note = 'See ' + 'T' + '123'
        pointer = '<!-- ape -->\n' + note + '\n<!-- /ape -->\n'
        self.write('AGENTS.md', pointer + note + '\n' + pointer)
        self.write('src/AGENTS.md', pointer)
        self.assertEqual([(path, line) for path, line, _, _ in refs.scan(self.root)],
                         [('AGENTS.md', 4), ('AGENTS.md', 6), ('src/AGENTS.md', 2)])
        self.write('AGENTS.md', '<!-- ape -->\n' + note)
        self.assertIn(('AGENTS.md', 2, 'task ID', note[4:]), list(refs.scan(self.root)))

    def test_macro_names_are_data_but_the_header_is_prose(self):
        macro = 'B' + '54'
        path = 'src/checker/c_macros.txt'
        self.write(path, f'# See {macro}\nABDAY_1\n{macro}\n')
        self.write('other.txt', macro)
        self.assertEqual(list(refs.scan(self.root)), [('other.txt', 1, 'batch ID', macro),
                                                     (path, 1, 'batch ID', macro)])


GIT_ENV = dict(os.environ, GIT_AUTHOR_NAME='A', GIT_AUTHOR_EMAIL='a@example.com', GIT_COMMITTER_NAME='A',
               GIT_COMMITTER_EMAIL='a@example.com', GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM='1')
HOOKS = Path(refs.__file__).resolve().parent / 'hooks'


class CommitMessages(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.git('init', '-q', '-b', 'main', 'repo')
        self.git('init', '-q', '--bare', 'remote.git')
        self.repo = self.root / 'repo'
        self.git('remote', 'add', 'origin', self.root / 'remote.git')

    def git(self, *args):
        cwd = self.repo if hasattr(self, 'repo') else self.root
        return subprocess.run(['git', '-c', f'core.hooksPath={HOOKS}', *map(str, args)], cwd=cwd, env=GIT_ENV,
                              capture_output=True, text=True)

    def commit(self, message):
        self.assertEqual(self.git('commit', '-q', '--allow-empty', '-m', message).returncode, 0)
        return self.git('rev-parse', 'HEAD').stdout.strip()

    def test_a_message_is_prose_without_the_files_exemptions(self):
        port = 'bench/ap' 'e/rust/'
        self.commit(f'perf(bench): the ap' f'e port in {port} runs its swarm\n\nNo citation.')
        bad = self.commit(f'fix(bench): {port} keeps its order\n\nSince T' '123 built it, see D' '5.')
        self.assertEqual(list(refs.messages(self.repo, ['HEAD'])), [
            (bad, 3, 'task ID', 'T' '123', 'Since T' '123 built it, see D' '5.'),
            (bad, 3, 'decision ID', 'D' '5', 'Since T' '123 built it, see D' '5.')])
        out = io.StringIO()
        with patch.object(refs, 'ROOT', self.repo), contextlib.redirect_stdout(out):
            self.assertEqual(refs.main(['--messages', 'HEAD~1']), 0)
            self.assertEqual(refs.main(['--messages']), 1)
        self.assertEqual(out.getvalue().splitlines()[-3:], [
            f"{bad[:12]} message line 3: decision ID: 'D" "5'", '    Since T' '123 built it, see D' '5.',
            'private references in commit messages: 2 hit(s)'])

    def test_the_hook_refuses_a_push_that_would_publish_a_private_reference(self):
        self.commit('feat: first')
        self.assertEqual(self.git('push', '-q', 'origin', 'main').returncode, 0)
        for message in ('fix(cache): faster (T' '123)', 'docs: per D' '5', 'chore: what the orchestr' 'ator asked'):
            with self.subTest(message=message):
                self.commit('feat: clean on top')
                self.commit(f'{message}\n\nBody.')
                push = self.git('push', 'origin', 'main')
                self.assertEqual(push.returncode, 1, push.stderr)
                self.assertIn('push refused', push.stderr)
                self.assertIn('message line 1: ', push.stderr)
                self.assertIn(f'\n    {message}\n', push.stderr)
                self.git('reset', '-q', '--hard', 'origin/main')
        self.assertEqual(self.git('ls-remote', 'origin').stdout.split(), [self.git('rev-parse', 'HEAD').stdout.strip(),
                                                                            'refs/heads/main'])
        # A ref name is published too.
        branch = 'ap' 'e/T' '123-fix'
        push = self.git('push', 'origin', f'main:refs/heads/{branch}')
        self.assertEqual(push.returncode, 1, push.stderr)
        self.assertIn(f'ref refs/heads/{branch}: private directory', push.stderr)
        self.assertIn(f"task ID: 'T" "123-fix'", push.stderr)
        # The commits a ref already holds on the remote are not checked again; deleting publishes nothing.
        leaked = self.commit('fix: per D' '5')
        self.assertEqual(self.git('push', '-q', '--no-verify', 'origin', 'main:refs/heads/side').returncode, 0)
        self.commit('feat: clean')
        self.assertEqual(self.git('push', '-q', 'origin', 'HEAD:refs/heads/side').returncode, 0)
        self.assertEqual(self.git('push', '-q', 'origin', ':refs/heads/side').returncode, 0)
        # A remote-tracking ref is no proof the remote has a commit: it outlives the remote's branch.
        self.git('update-ref', 'refs/remotes/origin/stale', leaked)
        for target in ('origin', self.root / 'remote.git'):
            with self.subTest(target=target):
                push = self.git('push', target, 'HEAD:refs/heads/next')
                self.assertEqual(push.returncode, 1, push.stderr)
                self.assertIn(f"commit {leaked[:12]} message line 1: decision ID: 'D" "5'", push.stderr)
        # One bad ref among several refuses the whole push.
        before = self.git('ls-remote', 'origin').stdout
        self.git('reset', '-q', '--hard', 'origin/main')
        self.commit('feat: clean again')
        push = self.git('push', 'origin', 'HEAD:refs/heads/main', f'{leaked}:refs/heads/other')
        self.assertEqual(push.returncode, 1, push.stderr)
        self.assertEqual(self.git('ls-remote', 'origin').stdout, before)

    def test_the_hook_refuses_when_its_check_fails(self):
        self.commit('feat: first')
        # Three fields where git writes four.
        run = subprocess.run([HOOKS / 'pre-push', 'origin', 'x'], input='refs/heads/main 0123 refs/heads/main\n',
                             cwd=self.repo, env=GIT_ENV, capture_output=True, text=True)
        self.assertEqual(run.returncode, 1, run.stderr)
        self.assertIn('push refused: the private-reference check failed: ValueError', run.stderr)


if __name__ == '__main__':
    unittest.main()
