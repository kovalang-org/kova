"""Check object hits through the CLI, without a wall-time threshold, and that cold and warm
builds write the same executable."""

import os
from pathlib import Path
import shutil
import subprocess
import sys

# On macOS a build links the install's archives of the runtime and of `std`'s C, so the
# cache holds the package's objects alone; a sanitized build there compiles the runtime and doesn't
# keep it. On Linux a build with the system `cc` links the objects of `std`'s C that the install
# ships (`std-pie`), if it does; any other build compiles `std`'s C and keeps it. It links the
# install's runtime object but where it compiles the runtime too and keeps it (`runtime`): under a
# sanitizer, or for another Linux.
MACOS = sys.platform == 'darwin'
SHARED_LIBRARY = 'libcache_probe.dylib' if MACOS else 'libcache_probe.so'


def write_package(root, *, library=False):
    (root / 'src').mkdir(parents=True)
    (root / 'kova.toml').write_text('name = "cache_probe"\nversion = "0.1.0"\n\n[c]\nsources = ["input.c"]\n')
    (root / 'input.c').write_text('double cache_probe_input(double x) { return x; }\n')
    (root / 'c.h').write_text('''double cache_probe_input(double x);
static inline double cache_probe_value(double x) { return cache_probe_input(x); }
''')
    source = '''import c
import std::math

#c(never_blocks)
fn value() f64 {
    return math::sin(c::cache_probe_value(1.0))
}
'''
    entry = '''
export fn cached_value() f64 {
    return value()
}
''' if library else '''
fn main() {
    if value() == 0.0 {
        panic("unexpected zero")
    }
}
'''
    (root / 'src/main.kova').write_text(source + entry)
    (root / 'src/main.test.kova').write_text('''import std::testing

test "cache probe" {
    testing::expect(value() != 0.0)
}
''')


def entries(cache):
    return {p: p.stat() for store in ('obj', 'std-c/obj')
            for p in (cache / store).glob('*') if p.suffix in ('.o', '.deps')}


def expect_symbols(paths, expected, route):
    symbols = set(subprocess.check_output(['nm', '-j', '--defined-only', *paths], text=True).splitlines()) if paths else set()
    # Library objects may namespace their private symbols.
    missing = {name for name in expected if not any(s.endswith(name) for s in symbols)}
    assert not missing, f'{route}: cold build did not cache {", ".join(sorted(missing))}'


def ships_std(kova):
    """Whether the install has `std`'s C compiled for this machine's glibc."""
    return (kova.parent / f'kova-runtime/std-pie/{os.uname().machine}-linux-gnu/receipts').is_file()


def check(kova, work, target, route, cc, args, *, written=False, runs=True, mixed=True, library=False, runtime=False):
    out = work / route
    out.mkdir()
    cache = out / 'cache' / 'kova'
    env = dict(os.environ, XDG_CACHE_HOME=str(cache.parent), KOVA_CACHE_MIB='5120', CC=cc)
    cmd = [kova, *args[:1], *(['--out-dir=.'] if args[0] == 'build' else []), *args[1:], target]
    product = out / ('cache_probe' if mixed else target.stem)

    def run():
        subprocess.run(cmd, cwd=out, env=env, check=True)
        if library:
            for name in ('libcache_probe.a', SHARED_LIBRARY, 'cache_probe.h'):
                assert (out / name).is_file(), f'{route}: missing {name}'
        elif written and runs:
            subprocess.run([product], cwd=out, env=env, check=True)

    def executable():
        return product.read_bytes() if written else None

    run()
    cold = entries(cache)
    cold_executable = executable()
    if mixed:
        expect_symbols([p for p in cold if p.parent == cache / 'obj' and p.suffix == '.o'],
                       {'cache_probe_input', 'cache_probe_value', *(('kova_native_status',) if runtime and not MACOS else ())}, route)
        std = [p for p in cold if p.name.startswith('std-') and p.suffix == '.o']
        if MACOS or cc == 'cc' and not library and ships_std(kova):
            assert not std, f"{route}: compiled std's C, which the install ships"
        else:
            expect_symbols(std, {'kova_math_sin'}, route)
    else:
        assert not cold, f'{route}: pure build unexpectedly uses the C object cache'
    # Set each object's access time ahead of its mtime, so relatime won't advance it
    # implicitly. A hit pins and touches the object; a discarded lookup cannot.
    untouched = {}
    for p, st in cold.items():
        if p.suffix == '.o':
            os.utime(p, ns=(st.st_mtime_ns + 60_000_000_000, st.st_mtime_ns))
            untouched[p] = p.stat().st_atime_ns
    run()
    warm = entries(cache)
    # What the warm build skipped changes no code the compiler writes.
    assert executable() == cold_executable, f'{route}: warm build wrote a different executable'
    assert cold.keys() == warm.keys(), f'{route}: warm build changed the set of cache entries'
    for p, st in warm.items():
        assert (st.st_ino, st.st_mtime_ns) == (cold[p].st_ino, cold[p].st_mtime_ns), f'{route}: replaced {p.name}'
        if p in untouched:
            assert st.st_atime_ns != untouched[p], f'{route}: did not reuse {p.name}'
    print(f'{route}: reused {len(untouched)} C objects' if mixed else f'{route}: no C compilation needed', flush=True)


def main(kova, work, variant):
    # Each route gets its own cold cache. Bound the number of cold builds per watchdog: a
    # sanitized build compiles the runtime, so runs and builds under a sanitizer are two variants.
    if variant in ('system', 'sanitized-run', 'sanitized-build'):
        mixed = work / 'mixed'
        write_package(mixed)
        if variant == 'system':
            check(kova, work, mixed, 'plain', 'cc', ['run'])
            check(kova, work, mixed, 'release', 'cc', ['run', '--release'])
            # A named compiler builds `std`'s C even where the install ships it.
            check(kova, work, mixed, 'clang', 'clang', ['run', '--release'])
            check(kova, work, mixed, 'checking-heap', 'cc', ['run', '--release', '--internal-checked-heap'])
            check(kova, work, mixed, 'written-glibc', 'cc', ['build', '--release'], written=True)
            check(kova, work, mixed, 'tests', 'cc', ['test', '--release'])
            # Another Linux's: Clang with the target's flags and the bundle's headers, linked by LLD.
            if not MACOS and shutil.which('ld.lld'):
                other = 'linux-arm64' if os.uname().machine == 'x86_64' else 'linux-x86_64'
                check(kova, work, mixed, 'cross', 'clang', ['build', '--release', f'--target={other}'],
                      written=True, runs=False, runtime=True)
        elif variant == 'sanitized-run':
            check(kova, work, mixed, 'sanitized', 'clang', ['run', '--release', '--sanitize'], runtime=True)
            # The versioned spelling must also reuse the runtime from another temporary directory.
            clang = Path(shutil.which('clang')).resolve()
            if clang.name.startswith('clang-') and clang.name[6:].isdigit():
                check(kova, work, mixed, 'sanitized-versioned', str(clang), ['run', '--release', '--sanitize'], runtime=True)
            check(kova, work, mixed, 'thread-sanitized', 'clang', ['run', '--release', '--sanitize=thread'], runtime=True)
        else:
            check(kova, work, mixed, 'written-sanitized', 'clang', ['build', '--release', '--sanitize'], written=True,
                  runtime=True)
            check(kova, work, mixed, 'tests-sanitized', 'clang', ['test', '--release', '--sanitize'], runtime=True)
        return
    if variant != 'library-and-pure':
        raise ValueError(f'unknown warm-object-cache variant: {variant}')
    library = work / 'library'
    write_package(library, library=True)
    check(kova, work, library, 'written-library', 'cc', ['build', '--release'], library=True)
    if not MACOS:  # kova makes sanitized code for Linux alone
        check(kova, work, library, 'written-library-sanitized', 'clang', ['build', '--release', '--sanitize'],
              library=True, runtime=True)
    pure = work / 'pure.kova'
    pure.write_text('''import std::math

fn main() {
    if math::sin(1.0) == 0.0 {
        panic("unexpected zero")
    }
}
''')
    check(kova, work, pure, 'fileless', '/no-system-cc', ['run', '--release'], mixed=False)
    check(kova, work, pure, 'written-static', '/no-system-cc', ['build', '--release'], written=True, mixed=False)


if __name__ == '__main__':
    main(Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3])
