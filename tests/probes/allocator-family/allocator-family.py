#!/usr/bin/env python3
"""Check allocator pairing and clone cleanup under a glibc interposer."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from executable import copy_executable  # noqa: E402

kova = Path(sys.argv[1]).resolve()


def libc_heap_compiler(root):
    """This `kova`, run from `root`, its plain shared runtimes swapped for the checking heap's.

    The plain runtimes allocate from a heap of their own that exports no names, which an
    interposer can't see. The checking heap's runtimes are the same code on the C library's
    allocation functions, which stay unchecked until a run turns the checks on: so through this
    compiler an interposer sees every allocation native code and the runtime make."""
    support = root / 'kova-runtime'
    support.mkdir()
    for item in (kova.parent / 'kova-runtime').iterdir():
        name = item.name
        if name.startswith('libkova-runtime-') and name.endswith('.so') and not name.endswith('-checked.so'):
            item = item.with_name(name.removesuffix('.so') + '-checked.so')
        (support / name).symlink_to(item)
    # The helper finds its runtime beside the executable it runs from, not through a symlink.
    compiler = root / kova.name
    # Creating or removing a hard link changes the compiler's ctime, invalidating
    # build receipts in tests running alongside this one.
    copy_executable(kova, compiler)
    return compiler


libc_root = tempfile.TemporaryDirectory(prefix='allocator-family-libc-', dir=os.environ.get('TMPDIR', '/var/tmp'))
libc_kova = libc_heap_compiler(Path(libc_root.name))
with tempfile.TemporaryDirectory(prefix='allocator-family-', dir=os.environ.get('TMPDIR', '/var/tmp')) as tmp:
    root = Path(tmp)
    lib = root / 'interpose.so'
    source = Path(__file__).with_suffix('.c')
    subprocess.run(['cc', '-Wall', '-Wextra', '-Werror', '-shared', '-fPIC', '-o', lib, source], check=True)
    pkg = root / 'program'
    pkg.mkdir()
    entry = pkg / 'main.kova'
    text = 'x' * 48828  # String.clone allocates this length plus the terminating NUL.
    entry.write_text(f'''fn main() u8 {{
    let text: String = "{text}".clone()
    if text.len() != {len(text)} {{
        return 1
    }}
    return 0
}}
''')
    env = dict(os.environ, TMPDIR=tmp, XDG_CACHE_HOME=str(root / 'cache'), LD_PRELOAD=str(lib))
    def expect_free_trace(expected):
        for tier in ((), ('--release',)):
            result = subprocess.run([libc_kova, 'run', *tier, entry], env=dict(env, CC='/dev/null'), capture_output=True, timeout=30)
            assert (result.returncode, result.stdout, result.stderr) == (0, b'', expected), (tier, result)

    expect_free_trace(b'paired free\n')
    prefix = 'é' + 'x' * (40171 - len('é'.encode()))
    # Each failed piece must leave no buffer. On success a plain interpolation reserves
    # the whole string; a field with a width grows the prefix for the last byte and NUL.
    for spec, allocation in (('', b'builder reserved\n'), (':>1', b'builder allocated\nbuilder grew\n')):
        entry.write_text(f'''import std

enum Fault implements std::Error {{
    Missing,
}}

fn segment(fail: bool) String!Fault {{
    if fail {{
        return Fault.Missing
    }}
    return "!"
}}

fn interpolate(fail: bool) usize!Fault {{
    let earlier: String = "{text}".clone()
    let made: String = "{prefix}${{try segment(fail){spec}}}"
    return earlier.len() + made.len()
}}

fn main() u8 {{
    if interpolate(true).error == null {{
        return 1
    }}
    let got: usize!Fault = interpolate(false)
    if got.error != null {{
        return 2
    }}
    if got != {len(text) + 40172} {{
        return 3
    }}
    return 0
}}
''')
        expect_free_trace(b'paired free\n' + allocation + b'builder terminated\nbuilder freed\npaired free\n')
print('allocator family: both native tiers agree on growth, termination and try cleanup order')

with tempfile.TemporaryDirectory(prefix='list-clone-', dir=os.environ.get('TMPDIR', '/var/tmp')) as tmp:
    root = Path(tmp)
    pkg = root / 'program'
    pkg.mkdir()
    entry = pkg / 'main.kova'
    env = dict(os.environ, TMPDIR=tmp, XDG_CACHE_HOME=str(root / 'cache'))

    def run(flags, e=env, compiler=kova):
        p = subprocess.run([compiler, 'run', *flags, entry], env=e, capture_output=True, timeout=30)
        return p.returncode, p.stdout, p.stderr

    entry.write_text('''struct Unit {}

struct Packet {
    kind: u32,
    words: List<u32>,
}

fn check_packet(early: bool) u8 {
    var source = Packet{ kind: 42, words: List<u32>.from([1, 66051, 67438087, 8, 9, 10, 11, 12]) }
    source.words->reserve(17)
    source.words->drop_first(1)
    var cloned = source.clone()
    if cloned.kind != 42 || cloned.words.len() != 7 || cloned.words[0] != 66051 || cloned.words[6] != 12 {
        return 1
    }
    cloned.words[0] = 123
    if source.words[0] != 66051 {
        return 2
    }
    if early {
        return 0
    }
    source.words[1] = 456
    if cloned.words[1] != 67438087 {
        return 3
    }
    return 0
}

fn main() u8 {
    var bytes = List<u8>.from([42, 43, 44])
    var cloned = bytes.clone()
    cloned[1] = 90
    bytes[0] = 99
    if bytes[1] != 43 || cloned[0] != 42 || cloned.len() != 3 {
        return 4
    }
    bytes->clear()
    var empty = bytes.clone()
    if empty.len() != 0 {
        return 5
    }
    empty->push(12)
    if bytes.len() != 0 || empty[0] != 12 {
        return 6
    }
    let units = List<Unit>.from([Unit{}, Unit{}])
    var other = units.clone()
    other->push(Unit{})
    if units.len() != 2 || other.len() != 3 {
        return 7
    }
    return check_packet(true) + check_packet(false)
}
''')
    subprocess.run([kova, 'check', entry], env=env, check=True, capture_output=True, timeout=30)
    for tier in ([], ['--release']):
        want = (0, b'', b'')
        for flags in (tier, [*tier, '--internal-checked-heap']):
            got = run(flags, dict(env, CC='/dev/null'))
            assert got == want, (flags, got)

    # One allocation size belongs only to the clone, not the source, which
    # reserves more than its live run. Fail that allocation in both tiers.
    entry.write_text('''fn main() u8 {
    var source = List<u32>.new()
    source->reserve(62512)
    for i in 0..<62506 {
        source->push(u32(i))
    }
    let cloned = source.clone()
    return u8(cloned.len() % 256)
}
''')
    subprocess.run([kova, 'check', entry], env=env, check=True, capture_output=True, timeout=30)
    lib = root / 'fail-clone.so'
    source = root / 'fail-clone.c'
    source.write_text('''#include <stddef.h>
extern void *__libc_realloc(void *, size_t);
extern void *__libc_malloc(size_t);
void *malloc(size_t size) {
    if (size == 62506 * sizeof(unsigned)) return NULL;
    return __libc_malloc(size);
}
void *realloc(void *p, size_t size) {
    if (p == NULL && size == 62506 * sizeof(unsigned)) return NULL;
    return __libc_realloc(p, size);
}
''')
    subprocess.run(['cc', '-Wall', '-Wextra', '-Werror', '-shared', '-fPIC', '-o', lib, source], check=True)
    failure = dict(env, LD_PRELOAD=str(lib))
    for tier in ([], ['--release']):
        got = run(tier, dict(failure, CC='/dev/null'), libc_kova)
        assert got[:2] == (128 + signal.SIGABRT, b'') and got[2].startswith(b'panic: out of memory at main.kova:7:'), got
print('List clone: both native tiers agree on independent live runs, empty lists, cleanup and allocation failure')

with tempfile.TemporaryDirectory(prefix='owning-list-clone-', dir=os.environ.get('TMPDIR', '/var/tmp')) as tmp:
    root = Path(tmp)
    pkg = root / 'program'
    pkg.mkdir()
    entry = pkg / 'main.kova'
    env = dict(os.environ, TMPDIR=tmp, XDG_CACHE_HOME=str(root / 'cache'))

    def run(flags, e=env, compiler=kova):
        p = subprocess.run([compiler, 'run', *flags, entry], env=e, capture_output=True, timeout=30)
        return p.returncode, p.stdout, p.stderr

    entry.write_bytes(Path(__file__).with_name('owning-list-clone.kova').read_bytes())
    subprocess.run([kova, 'check', entry], env=env, check=True, capture_output=True, timeout=30)
    for tier in ([], ['--release']):
        for flags in (tier, [*tier, '--internal-checked-heap']):
            got = run(flags, dict(env, CC='/dev/null'))
            assert got == (0, b'', b''), (flags, got)

    # Source items allocate once at each size. During the clone, the first
    # inner run completes, then the first String in the next run fails.
    # A shallow or reversed clone won't match the allocation trace.
    # The two sizes also occupy different numbers of pages in the checking heap, which maps
    # each, with its terminator, in whole pages of 4, 16 or 64 KiB.
    first, second = 'a' * 50112, 'b' * 70002
    page = os.sysconf('SC_PAGE_SIZE')
    first_map, second_map = ((len(s) + page) // page * page for s in (first, second))
    assert first_map != second_map
    entry.write_text(f'''fn main() u8 {{
    var left = List<String>.new()
    left->push("{first}".clone())
    var right = List<String>.new()
    right->push("{second}".clone())
    let source = List<List<String>>.from([own left, own right])
    let cloned = source.clone()
    return u8(cloned.len())
}}
''')
    subprocess.run([kova, 'check', entry], env=env, check=True, capture_output=True, timeout=30)
    clone_line = next(i for i, line in enumerate(entry.read_text().splitlines(), 1) if 'source.clone()' in line)
    panic = f'first item cloned\npanic: out of memory at main.kova:{clone_line}:'.encode()
    lib = root / 'fail-item.so'
    interposer = root / 'fail-item.c'
    interposer.write_text(f'''#include <errno.h>
#include <stddef.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>
extern void *__libc_malloc(size_t);
extern void __libc_free(void *);
static _Thread_local unsigned first_allocs, second_allocs, first_maps, second_maps;
static _Thread_local int fail_fallback;
static _Thread_local void *cloned_prefix;
void *malloc(size_t size) {{
    if (fail_fallback) {{
        fail_fallback = 0;
        static const char marked[] = "checking heap fallback failed\\n";
        (void)write(2, marked, sizeof marked - 1);
        return NULL;
    }}
    if (size == {len(second) + 1} && ++second_allocs == 2) return NULL;
    void *p = __libc_malloc(size);
    if (p && size == {len(first) + 1} && ++first_allocs == 2) {{
        cloned_prefix = p;
        (void)write(2, "first item cloned\\n", 18);
    }}
    return p;
}}
void free(void *p) {{
    if (p && p == cloned_prefix) {{
        static const char marked[] = "cloned prefix freed\\n";
        (void)write(2, marked, sizeof marked - 1);
    }}
    __libc_free(p);
}}
void *mmap(void *addr, size_t size, int prot, int flags, int fd, off_t offset) {{
    // Large checking-heap allocations map whole pages, then fall back to malloc.
    const int guarded = addr == NULL && prot == (PROT_READ | PROT_WRITE) && (flags & ~MAP_NORESERVE) == (MAP_PRIVATE | MAP_ANONYMOUS);
    if (guarded && size == {second_map} && ++second_maps == 2) {{
        fail_fallback = 1;
        errno = ENOMEM;
        return MAP_FAILED;
    }}
    void *p = (void *)syscall(SYS_mmap, addr, size, prot, flags, fd, offset);
    if (p != MAP_FAILED && guarded && size == {first_map} && ++first_maps == 2) {{
        static const char marked[] = "first item cloned in checking heap\\n";
        (void)write(2, marked, sizeof marked - 1);
    }}
    return p;
}}
''')
    subprocess.run(['cc', '-Wall', '-Wextra', '-Werror', '-shared', '-fPIC', '-o', lib, interposer], check=True)
    failure = dict(env, LD_PRELOAD=str(lib), CC='/dev/null')
    for tier in ([], ['--release']):
        want = run(tier, failure, libc_kova)
        assert want[:2] == (128 + signal.SIGABRT, b''), (tier, want)
        assert want[2].startswith(panic) and b'cloned prefix freed\n' not in want[2], (tier, want)
        # Require both stages of checking heap failure and no entry-return report.
        got = run([*tier, '--internal-checked-heap'], failure)
        checked_stderr = want[2].replace(
            b'first item cloned\n', b'first item cloned in checking heap\nchecking heap fallback failed\n', 1)
        assert got == (want[0], want[1], checked_stderr), (tier, got, want)
print('Owning List clone: both native tiers agree on independent nested and empty lists and mid-run allocation failure (also with checking heap)')
libc_root.cleanup()
