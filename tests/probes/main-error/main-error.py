#!/usr/bin/env python3
"""Check errors and panics from main on the hosted, static and system-linked routes."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

from program_exit import capture_to_exit

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from kova_output import executable_path, without_package_banner  # noqa: E402

kova = Path(sys.argv[1]).resolve()
source = '''import std
import std::stderr
import std::stdout

struct Failure implements std::Error, std::Format, std::Cleanup {
    words: List<String>,
    cause: std::IoError,
}

fn format_failure() !std::IoError {
    return std::IoError.Other
}

fn (e: Failure).format(out: mut String) {
    // Handling further failures while formatting cannot replace this error's trace.
    for _ in 0..<40 {
        if format_failure().error != null {}
    }
    out->append("opening ${e.words[0]}: ${e.cause}")
    if e.words[0].len() == 1 {
        panic("format panicked after appending")
    }
}

fn (e: mut Failure)->cleanup() {
    if e.words[0].len() == 2 {
        panic("cleanup panicked after printing")
    }
}

fn check(args: []String) !Failure {
    if args.len() == 2 {
        var words = List<String>.new()
        words->push(args[1].clone())
        return Failure{ words: own words, cause: std::IoError.NotFound }
    }
}

fn main(args: []String, io: std::Io) RESULT!Failure {
    if args.len() == 3 {
        panic("main error adapter probe")
    }
    if stdout::print("begin\\n", io).error != null {}
    stderr::print("attempt\\n", io)
    try check(args)
    SUCCESS
}
'''

def trace_suffix(tier, filename, text, *sites):
    if tier:
        return b''
    rows = ['error trace:\n']
    for expr, fn, kind in sites:
        (number, line), = ((n, line) for n, line in enumerate(text.splitlines(), 1) if expr in line)
        rows.append(f'  {filename}:{number}:{line.index(expr) + 1} in {fn} ({kind})\n')
    return ''.join(rows).encode()


with tempfile.TemporaryDirectory(prefix='main-error-', dir=os.getenv('TMPDIR', '/var/tmp')) as tmp:
    root = Path(tmp)
    env = dict(os.environ, TMPDIR=tmp, XDG_CACHE_HOME=str(root / 'cache'))
    # Poison the C toolchain for the two pure native routes: a program of Kova alone runs with no C compiler, and
    # on Linux builds with none too; macOS links every program through its `cc`.
    no_cc = dict(env, CC='/dev/null')
    no_cc_build = no_cc if sys.platform == 'linux' else env

    def run(argv, benv=env, *, combined=False, **kwargs):
        stderr = subprocess.STDOUT if combined else subprocess.PIPE
        p = subprocess.run(argv, env=benv, cwd=root, stdout=subprocess.PIPE, stderr=stderr, timeout=30, **kwargs)
        return (p.returncode, p.stdout, p.stderr)

    def run_written_panic(words, *, combined=False):
        p = capture_to_exit(['main_error', *words], timeout=30, combined=combined,
                            env=env, cwd=root, executable=exe)
        return (p.returncode, p.stdout, p.stderr)

    pure = root / 'pure' / 'main_error.kova'
    pure.parent.mkdir()
    mixed = root / 'mixed'
    (mixed / 'src').mkdir(parents=True)
    (mixed / 'kova.toml').write_text('name = "main_error"\nversion = "0.1.0"\n\n[c]\nsources = ["probe.c"]\n')
    (mixed / 'probe.c').write_text('void probe(void) {}\n')
    exe = root / 'main_error'

    def build(package, tier, benv=env):
        status, paths, diagnostics = run([kova, 'build', '--out-dir=.', *tier, package], benv)
        assert status == 0 and not without_package_banner(diagnostics, package, root), (package, diagnostics)
        assert executable_path(paths, root) == exe, (package, paths)

    for result, success, status in (('', 'return', 0), ('u8', 'return 231', 231)):
        for tier in ([], ['--release']):
            formatted = source.replace('RESULT', result).replace('SUCCESS', success)
            pure.write_text(formatted)
            (mixed / 'src' / 'main.kova').write_text(formatted)
            args = ([], ['missing'])
            trace = trace_suffix(tier, pure.name, formatted,
                                 ('Failure{ words:', 'check', 'returned'), ('try check(args)', 'main', 'try'))
            expected = ((status, b'begin\n', b'attempt\n'),
                        (1, b'begin\n', b'attempt\nopening missing: no such file or directory\n' + trace))
            reference = tuple(run([kova, 'run', *tier, pure, '--', *words], no_cc) for words in args)
            assert reference == expected, (result, tier, reference)
            # The adapter is not a second main frame in a development trace.
            panic_cases = [
                (['trigger', 'panic'], b'', b''),
                (['f'], b'begin\n', b'attempt\n'),
                (['dc'], b'begin\n', b'attempt\nopening dc: no such file or directory\n' + trace),
            ]
            panic_refs = []
            for words, stdout, prefix in panic_cases:
                want = run([kova, 'run', *tier, pure, '--', *words], no_cc)
                assert want[:2] == (128 + signal.SIGABRT, stdout), want
                assert want[2].startswith(prefix + b'panic: '), want
                panic_refs.append(want)
            for package, benv in ((pure, no_cc_build), (mixed, env)):
                build(package, tier, benv)
                path = os.fsencode(pure.name) if package == pure else b'src/main.kova'
                for words, (code, stdout, stderr) in zip(args, reference):
                    got = run(['main_error', *words], executable=exe)
                    want = (code, stdout, stderr.replace(os.fsencode(pure.name), path))
                    assert got == want, (result, tier, package, got, want)
                for (words, _, _), (_, stdout, stderr) in zip(panic_cases, panic_refs):
                    got = run_written_panic(words)
                    want = (-signal.SIGABRT, stdout, stderr.replace(os.fsencode(pure.name), path))
                    assert got == want, (result, tier, package, got, want)
                exe.unlink()

    # Exercise derived struct/enum text and std's own formatter. These also
    # cover an argument-free main, with no Io parameter to synthesize. The
    # IoError formatter is reached only by the generated main result adapter.
    for decl, err, text, error_type in (
        ('', 'std::IoError.NoSpace', b'no space left on the device\n', 'std::IoError'),
        ('enum Failure implements std::Error {\n    Gone,\n}', 'Failure.Gone', b'Failure.Gone\n', 'Failure'),
        ('enum Failure implements std::Error {\n    Open {\n        cause: std::IoError,\n    },\n}',
         'Failure.Open{ cause: std::IoError.NotFound }', b'Failure.Open{ cause: std::IoError.NotFound }\n', 'Failure'),
        ('struct Failure implements std::Error {\n    cause: std::IoError,\n}',
         'Failure{ cause: std::IoError.NotFound }', b'Failure{ cause: std::IoError.NotFound }\n', 'Failure'),
    ):
        header = f'import std\n\n{decl}\n\n' if decl else 'import std\n\n'
        formatted = f'{header}fn main() !{error_type} {{\n    return {err}\n}}\n'
        for file in (pure, mixed / 'src' / 'main.kova'):
            file.write_text(formatted)
        for tier in ([], ['--release']):
            got = run([kova, 'run', *tier, pure], no_cc)
            want = text + trace_suffix(tier, pure.name, formatted, (err, 'main', 'returned'))
            assert got == (1, b'', want), (decl, tier, got)
            for package, benv in ((pure, no_cc_build), (mixed, env)):
                build(package, tier, benv)
                got = run(['main_error'], executable=exe)
                path = pure.name if package == pure else 'src/main.kova'
                want = text + trace_suffix(tier, path, formatted, (err, 'main', 'returned'))
                assert got == (1, b'', want), (decl, tier, package, got)
                exe.unlink()

    # A standalone source path can contain control characters. A site must
    # still be exactly one line, so a path cannot look like another record.
    filename = 'two\nlines\r.kova'
    formatted = 'import std\n\nfn main() !std::IoError {\n    return std::IoError.Other\n}\n'
    (root / filename).write_text(formatted)
    got = run([kova, 'run', filename], no_cc)
    trace = trace_suffix([], r'two\nlines\r.kova', formatted, ('std::IoError.Other', 'main', 'returned'))
    assert got == (1, b'', b'the system call failed\n' + trace), got

    # Observe a real libc stdout buffer, not std::stdout's direct writes.
    # Merge the descriptors to check the order as well as the bytes.
    (mixed / 'c.h').write_text('void notice_drop(void);\n')
    (mixed / 'probe.c').write_text('''#include <stdio.h>
__attribute__((constructor)) static void init(void) {
    setvbuf(stdout, NULL, _IOFBF, BUFSIZ);
    fputs("buffered stdout\\n", stdout);
}
void notice_drop(void) { fputs("cleanup once\\n", stderr); }
''')
    (mixed / 'src' / 'main.kova').write_text('''import c
import std

struct Failure implements std::Error, std::Cleanup {
    word: String,
}

#c(never_blocks)
fn (e: mut Failure)->cleanup() {
    c::notice_drop()
    if e.word.len() == 1 {
        panic("cleanup aborted")
    }
}

fn main(args: []String) u8!Failure {
    return Failure{ word: args[1].clone() }
}
''')
    for tier in ([], ['--release']):
        build(mixed, tier)
        for word in ('error', 'x'):
            want = run([kova, 'run', *tier, mixed, '--', word], combined=True)
            want = (want[0], without_package_banner(want[1], mixed, root), want[2])
            trace = trace_suffix(tier, 'src/main.kova', (mixed / 'src' / 'main.kova').read_text(),
                                 ('Failure{ word:', 'main', 'returned'))
            prefix = f'Failure{{ word: "{word}" }}\n'.encode() + trace + b'cleanup once\n'
            if word == 'x':
                assert want[0] == 128 + signal.SIGABRT and want[1].startswith(prefix + b'panic: '), want
                assert b'buffered stdout' not in want[1], want
                got = run_written_panic([word], combined=True)
                assert got == (-signal.SIGABRT, want[1], None), (tier, got, want)
            else:
                got = run(['main_error', word], executable=exe, combined=True)
                assert got == want == (1, prefix + b'buffered stdout\n', None), (tier, got, want)
        exe.unlink()

print('main errors: !E and u8!E, owned error chains, cleanup, panics and stream ordering match their expected results')
