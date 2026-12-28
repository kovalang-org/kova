"""Check the compiler's streams and on-disk edits under real filesystem failures."""

import json
import os
from pathlib import Path
import resource
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest


STD = Path(__file__).resolve().parents[2] / 'lib/std'


def limit_file():
    resource.setrlimit(resource.RLIMIT_FSIZE, (4096, 4096))


class Commands(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name).resolve()
        self.env = dict(os.environ, KOVA_CACHE='1', XDG_CACHE_HOME=str(self.root / 'cache'))
        self.pkg = self.root / 'pkg'
        self.src = self.pkg / 'src'
        self.src.mkdir(parents=True)
        (self.pkg / 'kova.toml').write_text('name = "pkg"\nversion = "0.1.0"\n')
        self.banner = f'package pkg at {self.pkg}\n'

    def check(self, *args, status=0, out='', err='', limit=False):
        result = subprocess.run([kova, 'check', *args], env=self.env, capture_output=True,
                                preexec_fn=limit_file if limit else None)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (status, out.encode(), err.encode()))

    def test_stdout(self):
        with open('/dev/full', 'wb') as full:
            for stderr in (subprocess.PIPE, full):
                result = subprocess.run([kova, '--help'], stdout=full, stderr=stderr, env=self.env)
                self.assertEqual(result.returncode, 1)
                if stderr == subprocess.PIPE:
                    self.assertEqual(result.stderr, b'error: could not write to stdout: NoSpaceLeft\n')

    def test_repeated_format(self):
        clean = 'pub fn a() u32 {\n    return 1\n}\n'
        a, b = self.src / 'a.kova', self.src / 'b.kova'
        a.write_text(clean)
        for _ in range(2):
            b.write_text('pub fn  b() {}\n')
            self.check(self.pkg, out='formatted  src/b.kova\n', err=self.banner)
            self.assertEqual(a.read_text(), clean)
            self.assertEqual(b.read_text(), 'pub fn b() {}\n')

    def test_checkouts(self):
        other = self.root / 'other'
        for name in 'abc':
            (self.src / f'{name}.kova').write_text(f'pub fn {name}() u32 {{\n    return 1\n}}\n')
        shutil.copytree(self.pkg, other)
        for folder in (self.pkg, other):
            self.check(folder, err=f'package pkg at {folder}\n')
        changed = {self.pkg: 'b', other: 'c'}
        for folder, name in changed.items():
            (folder / f'src/{name}.kova').write_text(f'pub fn {name}() u32 {{\n    return 2\n}}\n')
        for folder in (self.pkg, other, self.pkg, other):
            self.check(folder, err=f'package pkg at {folder}\n')
            for name in 'abc':
                value = 2 if name == changed[folder] else 1
                self.assertEqual((folder / f'src/{name}.kova').read_text(),
                                 f'pub fn {name}() u32 {{\n    return {value}\n}}\n')

    def make_src_read_only(self):
        self.src.chmod(0o555)
        self.addCleanup(self.src.chmod, 0o755)
        if os.access(self.src, os.W_OK):
            self.skipTest('process bypasses directory permissions')

    def test_read_only(self):
        (self.src / 'main.kova').write_text('pub fn one() i64 {\n    return 1\n}\n')
        test = self.src / 'main.test.kova'
        original = 'import std::testing\n\ntest  "one" {\n    testing::expect(one() == 1)\n}\n'
        test.write_text(original)
        self.make_src_read_only()
        denied = (self.banner + "error: can't write `src/main.test.kova`, which is left "
                  f"as it was: the directory `{self.src}` isn't writable: make it writable")
        self.check(self.pkg, status=1, err=denied + ', or run `kova check --release`, which skips automatic '
                   'source rewrites\n')
        self.assertEqual(test.read_text(), original)
        test.write_text('test "one" {\n    println("one")\n}\n')
        for flags in ([], ['--release']):
            with self.subTest(flags=flags):
                self.check(*flags, '--apply=print', self.pkg, status=1, err=denied + '\n')

    def expect_test_error(self, target, expected):
        for flags in ([], ['--release']):
            with self.subTest(flags=flags):
                result = subprocess.run([kova, 'test', *flags, target], env=self.env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 1, result)
                self.assertEqual(result.stderr, expected)

    def worker(self, job, **options):
        request = dict(job=job, target=str(self.pkg), open=[], **options)
        result = subprocess.run([kova, '--internal-lsp-worker'], input=json.dumps(request),
                                env=self.env, capture_output=True, text=True, check=True)
        return json.loads(result.stdout)

    def test_unreadable_input(self):
        for path in (self.src / 'main.kova', self.src / 'main.test.kova', self.pkg / 'kova.toml'):
            with self.subTest(path=path):
                path.touch()
                path.chmod(0)
                try:
                    if os.access(path, os.R_OK):
                        self.skipTest('process bypasses file permissions')
                    error = f"error: can't read `{path}`: permission denied: make it readable\n"
                    for target in (self.pkg, self.src):
                        self.check(target, status=1, err=error)
                    commands = [['test', self.pkg], ['doc', '--list']]
                    if path.name != 'main.test.kova':
                        commands.extend([['run', self.pkg], ['build', self.pkg]])
                    if path.name != 'main.kova':
                        commands.append(['test', '--list', self.pkg])
                    for args in commands:
                        result = subprocess.run([kova, *args], cwd=self.pkg, env=self.env,
                                                capture_output=True, text=True)
                        self.assertEqual((result.returncode, result.stderr), (1, error), result)
                    self.assertEqual(self.worker('check')['reason'], error)
                finally:
                    path.chmod(0o644)

    def test_file_encoding(self):
        # Don't check a partial package and diagnose the missing declaration.
        (self.src / 'uses.kova').write_text('pub fn call() {\n    a()\n}\n')
        for path, text in ((self.src / 'a.kova', 'pub fn a() {}\n'),
                           (self.pkg / 'kova.toml', 'name = "pkg"\nversion = "0.1.0"\n')):
            for encoding in ('utf-8-sig', 'utf-16', 'utf-16-be', 'utf-16-le'):
                with self.subTest(path=path, encoding=encoding):
                    data = text.encode(encoding)
                    path.write_bytes(data)
                    problem = ('starts with a UTF-8 byte order mark' if encoding == 'utf-8-sig'
                               else 'looks like UTF-16')
                    self.check(self.pkg, status=1, err='' if path.parent == self.pkg else self.banner,
                               out=f'{path.relative_to(self.pkg)}:1:1: error[file-encoding]: this file {problem}\n'
                                   '  fix: save it as UTF-8 without a byte order mark\n\n1 error\n')
                    self.assertEqual(path.read_bytes(), data)
            path.write_text(text)

    def test_encoded_tests_are_not_an_empty_suite(self):
        path = self.src / 'a.test.kova'
        data = 'test "present" {}\n'.encode('utf-16-le')
        path.write_bytes(data)
        result = subprocess.run([kova, 'test', '--list', self.pkg], env=self.env,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result)
        self.assertIn('src/a.test.kova:1:1: error[file-encoding]', result.stderr)
        self.assertIsNone(self.worker('format', at={'path': str(path)})['text'])
        self.assertEqual(path.read_bytes(), data)

    def test_concurrent_save(self):
        # The test is always present, even while the directory changes. A
        # check that silently missed it would succeed.
        (self.src / 'a.kova').write_text('pub fn a() {}\n')
        test = self.src / 'a.test.kova'
        bad = 'test "must be checked" {\n    missing()\n}\n'
        test.write_text(bad)
        temporary = self.src / 'tmp_new.kova'
        staged = self.src / 'replacement'
        stop = threading.Event()

        def save():
            while not stop.is_set():
                temporary.touch()
                staged.write_text(bad)
                staged.replace(test)
                temporary.unlink()

        writer = threading.Thread(target=save)
        writer.start()
        try:
            for _ in range(20):
                result = subprocess.run([kova, 'check', self.pkg], env=self.env, capture_output=True, text=True)
                self.assertEqual((result.returncode, result.stderr), (1, self.banner), result)
                self.assertIn('src/a.test.kova:2:5: error[unknown-function]', result.stdout)
                listed = subprocess.run([kova, 'test', '--list', self.pkg], env=self.env,
                                        capture_output=True, text=True)
                self.assertEqual((listed.returncode, listed.stdout), (0, 'src/a.test.kova: must be checked\n'), listed)
                self.assertTrue(writer.is_alive())
        finally:
            stop.set()
            writer.join()

    def test_unreadable_package(self):
        self.env.pop('TMPDIR', None)
        self.pkg.chmod(0)
        self.addCleanup(self.pkg.chmod, 0o755)
        if os.access(self.pkg, os.R_OK):
            self.skipTest('process bypasses directory permissions')
        self.expect_test_error(self.pkg, f"error: can't read `{self.pkg}`: permission denied: "
                               "make its directories and files readable\n")

    def test_read_only_temp(self):
        test = self.root / 'a.test.kova'
        test.write_text('test "one" {}\n')
        self.make_src_read_only()
        for root in (self.src, self.src / 'missing'):
            self.env['TMPDIR'] = str(root)
            self.expect_test_error(test, f"error: can't write `{root}`, for a build's temporary files "
                                   "(`$TMPDIR`): permission denied: set `TMPDIR` to a directory you can write\n")

    def too_big(self, name):
        return (f"error: can't write `{name}`, which is left as it was: it would pass the limit on a file's size, "
                "`ulimit -f`: raise the limit, as `ulimit -f unlimited`, then run again\n")

    def test_format_limit(self):
        main = self.root / 'main.kova'
        original = 'fn  main() {\n' + '    // padding\n' * 400 + '}\n'
        main.write_text(original)
        before = set(self.root.iterdir())
        self.check(main, limit=True, status=1, err=self.too_big('main.kova'))
        self.assertEqual(set(self.root.iterdir()), before)
        self.assertEqual(main.read_bytes(), original.encode())
        self.check(main, out='formatted  main.kova\n')
        self.assertEqual(main.read_text(), original.replace('fn  main', 'fn main'))

    def test_atomic_edit(self):
        main, test = self.src / 'main.kova', self.src / 'main.test.kova'
        source = ('struct Acc {\n    total: i64,\n}\n\nfn add(a: mut Acc, n: i64) i64 {\n'
                  '    a.total += n\n    return a.total\n}\n')
        calls = ('import std::testing\n\ntest "adds" {\n    var a = Acc{ total: 0 }\n'
                 + ''.join(f'    testing::expect(add(mut a, 1) == {i})\n' for i in range(1, 121)) + '}\n')
        main.write_text(source)
        test.write_text(calls)
        args = '--release', '--apply=attach', self.pkg
        self.check(*args, limit=True, status=1, err=self.banner + self.too_big('src/main.test.kova'))
        self.assertEqual(main.read_bytes(), source.encode())
        self.assertEqual(test.read_bytes(), calls.encode())
        self.assertEqual(set(self.src.iterdir()), {main, test})
        self.check(*args, err=self.banner, out='applied 1 src/main.kova\napplied 1 src/main.test.kova\n'
                   'passes 2, applied 1, left 0\n')
        self.assertEqual(main.read_text(), source.replace('add(a: mut Acc, ', '(a: mut Acc)->add('))
        self.assertEqual(test.read_text(), calls.replace('add(mut a, 1)', 'a->add(1)'))

    def test_syntax_error_in_library(self):
        # A build numbers the interface functions and exports that a check only reads.
        (self.src / 'main.kova').write_text(
            'interface Shape {\n    fn (s: Self).area() f64\n}\n\n'
            'struct Square implements Shape {\n    side: f64,\n}\n\n'
            'fn (s: Square).area() f64 {\n    return s.side * s.side\n}\n\n'
            'fn total(shapes: []Square) f64 {\n    return shapes[0].area(\n}\n\n'
            'export c fn square_area(side: f64) f64 {\n    return Square{ side: side }.area()\n}\n')
        out = self.root / 'out'
        result = subprocess.run([kova, 'build', f'--out-dir={out}', self.pkg], env=self.env, capture_output=True)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn(b'src/main.kova:14:26: error[syntax]: ', result.stdout + result.stderr)
        self.assertNotIn(b'unhandled', result.stdout + result.stderr)

    def test_missing(self):
        main = self.root / 'main.kova'
        main.write_text('fn main() {}\n')
        std = self.root / 'std'
        missing = 'there is no such file or directory'
        prefix = f"error: can't read `{std}`: {missing}: "
        self.check(std, status=1, err=prefix + 'name an existing path in a package, or a standalone `.kova` file\n')
        flag = f'--std={std}'
        self.check(flag, main, status=1, out=prefix + 'pass the standard library source directory as `--std=<dir>`\n')
        first = min(path.relative_to(STD).as_posix() for path in STD.rglob('*.kova')
                    if not path.name.endswith('.test.kova'))
        path = std / first
        path.mkdir(parents=True)
        for cause in ('it is a directory', missing):
            self.check(flag, main, status=1, out=f"error: can't read `{path}`: {cause}: `{first}` is a file of "
                       "the `std` this `kova` was built with: name `std`'s source, or rebuild `kova`\n")
            if path.is_dir():
                path.rmdir()

    def edit_std(self, std, name, *edits):
        text = (STD / name).read_text()
        for old, new in edits:
            self.assertEqual(text.count(old), 1, old)
            text = text.replace(old, new)
        (std / name).write_text(text)
        return text

    def rejected(self, *args):
        result = subprocess.run([kova, 'check', *args], env=self.env, capture_output=True, text=True)
        self.assertEqual((result.returncode, result.stderr), (1, ''))
        return result.stdout

    def test_source_std(self):
        self.env['KOVA_CACHE'] = '0'
        std = shutil.copytree(STD, self.root / 'std')
        main = self.root / 'main.kova'
        main.write_text('import std::ascii\n\nfn main() {\n    if ascii::is_digit(0x31) {\n        return\n    }\n}\n')
        ascii_file = std / 'ascii/ascii.kova'
        header = 'pub fn is_digit(b: u8) bool {\n'
        text = ascii_file.read_text()
        self.assertEqual(text.count(header), 1)
        edited = text.replace(header, header + '    debug_print("digit")\n')
        ascii_file.write_text(edited)
        self.check(f'--std={std}', main)
        ascii_file.write_text(edited + '\npub fn broken() Missing {}\n')
        self.check(f'--std={std}', main, status=1,
                   out=f'std/ascii/ascii.kova:{len(edited.splitlines()) + 2}:17: error[unknown-type]: '
                   'there is no type `Missing`\n    pub fn broken() Missing {}\n                    ^\n'
                   '  fix: check the spelling or qualify the type with its module, as in `module::Missing`; '
                   'search with `kova doc --search Missing`\n\n1 error\n')
        ascii_file.write_text(text)
        # Rename both the check and its call: only the required declaration is missing.
        heap = std / 'heap.kova'
        original = heap.read_text()
        heap.write_text(original.replace('check_nan_item(', 'renamed_item('))
        shown = self.rejected(f'--std={std}', main)
        self.assertIn('error[missing-builtin]', shown)
        self.assertIn('`std::HeapCore.check_nan_item`', shown)
        heap.write_text(original)
        self.std_body_errors(std)

    def std_body_errors(self, std):
        flag = f'--std={std}'
        # Two broken bodies, the first of which the program doesn't call: its error is the whole report.
        main = self.root / 'main.kova'
        main.write_text('import std::hex\n\nfn main() {\n    if hex::decode("ab").error != null {\n'
                        '        return\n    }\n}\n')
        header = 'pub fn encode(bytes: []u8) String {\n'
        text = self.edit_std(std, 'hex/hex.kova', (header, header + '    let decode: u32 = 1\n'),
                             ('text.len() % 2 != 0', 'text.len() % 2 != missing_digit'))
        line = text[:text.index('    let decode')].count('\n') + 1
        shown = self.rejected(flag, main)
        self.assertEqual([x for x in shown.splitlines() if 'error[' in x or 'warning[' in x],
                         [f'std/hex/hex.kova:{line}:9: error[shadowing]: `decode` is the name of a function, at '
                          f'std/hex/hex.kova:{text[:text.index("pub fn decode(")].count(chr(10)) + 1}'])
        # std itself: a syntax error and a check's both, in bodies nothing calls.
        self.edit_std(std, 'hex/hex.kova')
        ascii_file = std / 'ascii/ascii.kova'
        text = ascii_file.read_text()
        ascii_file.write_text(text + '\nfn sum(xs: []u32) u32 {\n    var total: u32 = 0\n    for x, i in xs {\n'
                              '        total = total + x * u32(i)\n    }\n    return total\n}\n\n'
                              'pub fn all(xs: []u32) u32 {\n    return sum(xs[..])\n}\n')
        shown = self.rejected('--release', flag, std)
        self.assertIn('error[loop-order]', shown)
        self.assertIn('error[whole-slice]', shown)
        self.assertTrue(shown.endswith('\n2 errors\n'), shown)
        # Rules for std's pointers alone: the call that copies is for plain data, the one that moves for an owner.
        hex_file = std / 'hex/hex.kova'
        ascii_file.write_text(text)
        hex_text = hex_file.read_text()
        first = hex_text.index('import ')
        hex_file.write_text(hex_text[:first] + 'import std::ptr\n' + hex_text[first:] + '''
pub struct Cell<T> {
    at: Ptr<T>,
}

pub fn (c: Cell<T>).take() T {
    return ptr::read(c.at)
}

pub fn (c: Cell<T>).fill(x: own T) {
    ptr::write(c.at, own x)
}

pub fn moved(p: Ptr<u32>) u32 {
    return ptr::move_out(p)
}

pub fn put(p: Ptr<u32>) {
    ptr::move_in(p, 1)
}

pub fn (c: Cell<T>).copied(to: mut []T) {
    ptr::copy(mut to, c.at)
}
''')
        shown = self.rejected('--release', flag, std)
        self.assertEqual([x.split('[')[1].split(',')[0] for x in shown.splitlines() if 'error[' in x],
                         ['pointer-owner]: `ptr::read` copies what it points to',
                          'pointer-owner]: `ptr::write` copies a value there',
                          'pointer-plain]: `ptr::move_out` moves a value that owns',
                          'pointer-plain]: `ptr::move_in` moves a value that owns',
                          'pointer-owner]: `ptr::copy` copies items bit for bit'], shown)
        self.assertIn('`ptr::move_items(to, from, count)`', shown)
        hex_file.write_text(hex_text)
        # A release check reports std's formatting and leaves the file.
        untidy = text.replace('{\n    ', '{\n     ', 1)
        self.assertNotEqual(untidy, text)
        ascii_file.write_text(untidy)
        self.assertIn('error[format]: this file is not formatted', self.rejected('--release', flag, std))
        self.assertEqual(ascii_file.read_text(), untidy)


if __name__ == '__main__':
    kova = sys.argv.pop(1)
    result = unittest.main(exit=False, verbosity=2).result
    if not result.wasSuccessful():
        sys.exit(1)
    skipped = len(result.skipped)
    print(f'command I/O: {result.testsRun - skipped} passed, {skipped} skipped')
