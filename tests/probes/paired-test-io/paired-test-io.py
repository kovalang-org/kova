#!/usr/bin/env python3
"""Check hosted I/O, failure reports, file routing and selected reach."""
import ctypes as ctype
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from kova_output import selected_test_fragments, summary, test_counts  # noqa: E402
from source_layout import source_target  # noqa: E402

kova = Path(sys.argv[1]).resolve()

with tempfile.TemporaryDirectory(prefix='native-test-io-', dir=os.getenv('TMPDIR', '/var/tmp')) as tmp:
    root = Path(tmp)
    env = dict(os.environ, TMPDIR=tmp, XDG_CACHE_HOME=str(root / 'cache'))

    def run(pkg, mode=(), flags=(), *, fragments=False, no_cc=False, compiler=kova):
        return subprocess.run([compiler, 'test', *mode, *flags,
                               *(['--internal-test-fragments'] if fragments else []), source_target(pkg).relative_to(pkg)],
                              cwd=pkg, env=dict(env, **({'CC': '/dev/null'} if no_cc else {})),
                              input=b'not test stdin\n', capture_output=True, timeout=90)

    def format_package(pkg):
        p = subprocess.run([kova, 'check', source_target(pkg)], env=env, capture_output=True, timeout=90)
        assert p.returncode == 0, p

    def pair(pkg, passed, attempted, mode=(), flags=(), *, status=0, no_cc=False, selected=None, compiler=kova):
        n = run(pkg, mode, flags, fragments=selected is not None, no_cc=no_cc, compiler=compiler)
        stderr = n.stderr
        if selected is not None:
            count, stderr = selected_test_fragments(stderr)
            assert count is not None, n
            # The fast tier emits every reached body; release can inline.
            assert (1 <= count <= selected if '--release' in mode else count == selected), n
        assert (n.returncode, stderr) == (status, b''), n
        counts = summary(n.stdout)
        assert counts and (counts.total, counts.passed, counts.eligible) == (
            attempted, passed, 4 if selected is not None else None), n
        return n.stdout

    real = root / 'real'
    real.mkdir()
    (real / 'real.test.kova').write_text('''import std
import std::fs
import std::random
import std::stdout
import std::time

interface Size {
    fn (x: Self).size() u32
}

interface Score extends Size {
    fn (x: Self).score() u32
}

struct Item implements Score {
    n: u32,
}

fn (item: Item).size() u32 {
    return item.n
}

fn (item: Item).score() u32 {
    return item.n +% 1
}

fn count(x: Size) u32 {
    return x.size()
}

fn score(x: Score) u32 {
    return count(x) +% x.score()
}

fn stopped(cpu: std::Cpu) bool {
    return cpu.cancelled() || cpu.timed_out()
}

test "borrow a value and upcast through its witness" {
    let a = Item{ n: 5 }
    let b = Item{ n: 12 }
    if score(a) != 11 || score(b) != 25 {
        panic("wrong witness or receiver")
    }
}

test "live clock, cwd and CPU stop queries" (io: std::Io) {
    time::now(io)
    let cpu = io.cpu()
    if stopped(cpu) || (try fs::cwd(io)).len() == 0 {
        panic("bad BlockingIo")
    }
}

test "fill a buffer from live entropy" (io: std::Io) {
    var bytes = List<u8>.new()
    bytes->push(0)
    bytes->push(0)
    random::fill(mut bytes, io)
    if bytes.len() != 2 {
        panic("fill changed the buffer length")
    }
}

test "requesting a stop is idempotent and leaves other stops alone" {
    let stop = std::Stop.new()
    let other = std::Stop.new()
    let derived = stop.after(0s)
    if stop.requested() || derived.requested() {
        panic("a fresh stop was already requested")
    }
    stop.request()
    stop.request()
    if !stop.requested() || !derived.requested() || other.requested() {
        panic("stop request did not stay on its token")
    }
}

test "live stdout before a failure" (io: std::Io) {
    if stdout::print("the real output\\n", io).error != null {
        panic("print failed")
    }
    panic("show stdout")
}

test "a real errno becomes a Kova error" (io: std::Io) {
    try fs::mkdir("/proc/self/status", io)
}
''')
    format_package(real)
    env['KOVA_INTERNAL_IO_SELECT'] = 'threads'  # The ordinary compiler must ignore this.
    for source, suffix in ((kova, ''), (kova.with_name('kova-threads'), '-threads')):
        # Install only the selected DSOs, so two passing runs cannot use the same backend.
        support = root / 'compilers' / source.name / 'kova-runtime'
        support.mkdir(parents=True)
        compiler = shutil.copy2(source, support.parent)
        for tier in ('dev', 'release'):
            dso = f'libkova-runtime-{tier}{suffix}.so'
            (support / dso).symlink_to(kova.parent / 'kova-runtime' / dso)
        for mode in ((), ('--release',)):
            stdout = pair(real, 4, 6, mode, status=1, no_cc=True, compiler=compiler)
            assert b'the real output' in stdout and b'panic: show stdout' in stdout, stdout
            assert b'an error left the test through the `try` at ' in stdout and b': std::IoError.AlreadyExists\n' in stdout, stdout
            assert (b'      error trace:\n' in stdout) == ('--release' not in mode), stdout
    del env['KOVA_INTERNAL_IO_SELECT']

    class String(ctype.Structure):
        _fields_ = [('ptr', ctype.c_void_p), ('length', ctype.c_size_t), ('capacity', ctype.c_size_t)]

    for tier in ('dev', 'release'):
        # Exercise copy-on-first-write and the trailing NUL at the runtime boundary.
        runtime = ctype.CDLL(str(kova.parent / 'kova-runtime' / f'libkova-runtime-{tier}.so'))
        # The runtime's blocks are its own heap's, not the C library's: free them through the
        # entry native code frees with.
        free = runtime.kova_free_alloc
        free.argtypes = (ctype.c_void_p,)
        free.restype = None
        append = runtime.kova_native_append_hex_byte
        append.argtypes = (ctype.POINTER(String), ctype.c_uint8)
        append.restype = None
        empty = ctype.create_string_buffer(b"")
        out = String(ctype.addressof(empty), 0, 0)
        try:
            append(ctype.byref(out), 0xA3)
            assert (out.length, out.capacity) == (2, 4)
            assert ctype.string_at(out.ptr, out.length + 1) == b'A3\0'
        finally:
            if out.capacity:
                free(out.ptr)

    mixed = root / 'mixed'
    (mixed / 'src').mkdir(parents=True)
    (mixed / 'kova.toml').write_text('name = "mixed"\nversion = "0.1.0"\n')
    (mixed / 'src/mixed.test.kova').write_text('''import std
import std::path
import std::process
import std::testing

fn self_file(io: std::Io) String!std::IoError {
    return try process::executable(io)
}

test "written route" (io: std::Io) {
    let exe = try self_file(io)
    testing::expect(path::basename(exe) == "tests")
    let script = """
        if [ -n "$KOVA_PROBE_COPY_ELF" ]; then
            [ "$(stat -c %a "$(dirname "$(dirname "$0")")")" = 700 ] || exit 3
            cp "$0" "$KOVA_PROBE_COPY_ELF" || exit 4
            unset KOVA_PROBE_COPY_ELF
            exec "$0" 0 42
        fi
        """
    let cmd = process::Command.new("sh", ["-c", script, exe.clone()])
    let result = try cmd.run(process::Stdin.Empty, io)
    testing::expect(result.exit == process::Exit.Exited{ code: 0 })
}

fn executable(x: u32) u32 {
    return x +% 1
}

fn unrelated(x: u32) u32 {
    return x +% 2
}

test "selected" {
    testing::expect(executable(4) == 5)
}

test "another native test" {
    testing::expect(unrelated(4) == 6)
}

struct Row implements std::Equality {
    a: u32,
    b: u32,
    c: u32,
    d: u32,
    e: u32,
}

fn make_row(e: u32) Row {
    return Row{ a: 1, b: 1, c: 1, d: 1, e: e }
}

test "generated equality" {
    testing::expect(make_row(2) == make_row(2))
    testing::expect(make_row(2) != make_row(3))
}
''')
    format_package(mixed)
    for mode in ((), ('--release',)):
        pair(mixed, 4, 4, mode, no_cc=True)
        # Entry + its callee, and std's `testing::expect` of a comparison:
        # its helper for the operand type and the report it writes on a
        # failure, with that report's formatting. Its strings are dropped
        # inline: no cleanup runner, push helper or step. The equality test
        # adds two display helpers and one comparison for both operators:
        # Row has five fields, since a record of at most four integers and
        # bools is compared in place, with no function to count.
        for name, fragments in (('selected', 11), ('generated equality', 14)):
            out = pair(mixed, 1, 1, mode, (f'--internal-test={name}',), no_cc=True, selected=fragments)
            assert b'written route' not in out, out

    comparisons = root / 'comparison'
    comparisons.mkdir()
    (comparisons / 'comparison.test.kova').write_text('''import std

enum Key implements std::Equality {
    Zero,
    Number {
        n: u32,
    },
}

fn (a: Key).class() u32 {
    match a {
        Key.Zero => return 0
        Key.Number => {
            if a.n == 3 {
                panic("first comparator ran")
            }
            if a.n == 4 {
                panic("second comparator ran")
            }
            return a.n & 1
        }
    }
}

fn (a: Key) == (b: Key) bool {
    return a.class() == b.class()
}

struct Pair implements std::Equality {
    first: Key,
    second: Key,
}

test "declared equality and short circuit" {
    let a = Pair{first: Key.Zero, second: Key.Number{n: 4}}
    let b = Pair{first: Key.Number{n: 1}, second: Key.Zero}
    let c = Pair{first: Key.Number{n: 2}, second: Key.Zero}
    let d = Pair{first: Key.Zero, second: Key.Zero}
    if a == b || c != d {
        panic("wrong comparison")
    }
}

test "first mismatch can panic" {
    let a = Pair{first: Key.Number{n: 3}, second: Key.Number{n: 4}}
    let b = Pair{first: Key.Zero, second: Key.Zero}
    if a == b {
        panic("wrong comparison")
    }
}

struct Empty implements std::Equality {}

struct Items implements std::Equality {
    nothing: Empty,
    values: List<u32>,
}

test "empty field and list items" {
    var a = List<u32>.new()
    a->push(7)
    var b = List<u32>.new()
    b->push(7)
    let x = Items{nothing: Empty{}, values: own a}
    let y = Items{nothing: Empty{}, values: own b}
    if x != y {
        panic("lists compare by their elements")
    }
}
''')
    format_package(comparisons)
    for mode in ((), ('--release',)):
        out = pair(comparisons, 2, 3,
                   mode, status=1, no_cc=True)
        assert b'panic: first comparator ran' in out and b'second comparator ran' not in out, out

    # Copy the running ELF and exec it independently of the compiler driver.
    # Keep the basename checked by the test and look for the compiled roots:
    # one image holds every requested root, selected by its index.
    saved = root / 'tests'
    roots = 4
    elf_run = subprocess.run([kova, 'test'], cwd=mixed, capture_output=True, timeout=90, umask=0,
                             env=dict(env, CC='/dev/null', KOVA_PROBE_COPY_ELF=str(saved)))
    assert (elf_run.returncode, elf_run.stderr) == (0, b''), elf_run
    assert test_counts(elf_run.stdout, roots), elf_run
    assert not list(root.glob('kova-*')), list(root.iterdir())
    assert b'INTERP' not in subprocess.check_output(['readelf', '-l', str(saved)])
    # The static writer has no symbol table. Dev trace names are in the image.
    image = saved.read_bytes()
    assert b'test "written route"\0' in image
    again = subprocess.run([saved, '0', '42'], env=env, capture_output=True, timeout=30)
    assert (again.returncode, again.stdout, again.stderr) == (0, b'', b''), again
    for index in (str(roots), 'not-an-index'):
        wrong_entry = subprocess.run([saved, index, '42'], env=env, capture_output=True, timeout=30)
        assert wrong_entry.returncode == 2, wrong_entry
    saved.unlink()
    print('self-file ELF: static and re-executable, one image of every root')

    # Other declarations in the selected module still get checked. In dev,
    # selecting one test can leave a body unreached that the full suite reaches.
    (mixed / 'src/bad.test.kova').write_text('''import std::testing

fn invalid() u32 {
    return "not a number"
}
''')
    selected = ('--internal-test=selected',)
    format_package(mixed)
    full = run(mixed)
    one = run(mixed, flags=selected, no_cc=True)
    assert full.returncode == one.returncode == 0, (full, one)
    assert b'warning[type-mismatch]' in full.stdout, full
    assert b'warning[type-mismatch]' in one.stdout, one

    def same_errors(mode):
        full = run(mixed, mode, no_cc=True)
        one = run(mixed, mode, selected, no_cc=True)
        assert (full.returncode, full.stderr) == (1, b''), full
        assert b'error[type-mismatch]' in full.stdout, full
        assert (one.returncode, one.stdout, one.stderr) == (full.returncode, full.stdout, full.stderr), (full, one)

    same_errors(('--release',))
    # Now the *unselected* test makes the same invalid body reached.
    with (mixed / 'src/bad.test.kova').open('a') as f:
        f.write('''
test "unselected but invalid" {
    testing::expect(invalid() == 0)
}
''')
    assert run(mixed).returncode == 1
    one = run(mixed, flags=selected, no_cc=True)
    assert one.returncode == 0 and b'warning[type-mismatch]' in one.stdout, one
    same_errors(('--release',))

    streams = root / 'streams'
    (streams / 'src').mkdir(parents=True)
    (streams / 'kova.toml').write_text('name = "test_streams"\nversion = "0.1.0"\n\n[c]\nsources = ["probe.c"]\n')
    (streams / 'c.h').write_text('int probe_streams(void);\nvoid probe_exit(void);\n')
    (streams / 'probe.c').write_text('''#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

int probe_streams(void) {
    struct stat in, out, err;
    char byte;
    if (fstat(0, &in) || fstat(1, &out) || fstat(2, &err)) return 1;
    if (!S_ISCHR(in.st_mode) || !S_ISFIFO(out.st_mode) || !S_ISFIFO(err.st_mode)) return 2;
    if (read(0, &byte, 1) != 0 || write(0, "discard", 7) != 7) return 3;
    // Alternate writes beyond a pipe buffer; neither stream may starve the other.
    char block[4096];
    for (int i = 0; i < 128; ++i) {
        memset(block, 'a' + i % 2, sizeof block);
        if (write(1, block, sizeof block) != sizeof block) return 4;
        memset(block, 'x' + i % 2, sizeof block);
        if (write(2, block, sizeof block) != sizeof block) return 5;
    }
    if (write(2, " stderr end\\n", 12) != 12) return 6;
    if (write(1, " stdout end\\n", 12) != 12) return 7;
    return 0;
}

void probe_exit(void) { _exit(23); }
''')
    (streams / 'src' / 'streams.test.kova').write_text('''import c
import std::testing

#c(never_blocks)
test "test stdio is dev null and two pipes" {
    testing::expect(c::probe_streams() == 0)
    panic("show captured streams")
}

#c(never_blocks)
test "nonzero exit status" {
    c::probe_exit()
}
''')
    format_package(streams)
    out = pair(streams, 0, 2, status=1)
    # The test reporter groups stdout ahead of stderr even though the writes
    # alternate and the stderr suffix was written first.
    stdout = (b'a' * 4096 + b'b' * 4096) * 64 + b' stdout end\n'
    stderr = (b'x' * 4096 + b'y' * 4096) * 64 + b' stderr end\n'
    assert b'      ' + stdout + b'      ' + stderr in out
    assert b'panic: show captured streams' in out and b'exited with code 23' in out

print('native I/O: dev/release real auto/threads, entropy and interface upcast, simulated seed and trace, mixed self-file route, selected reach, process pipes and deadlines, test stdio capture and EOF')
