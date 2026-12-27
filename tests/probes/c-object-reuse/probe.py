"""A C object is reused across builds and checkouts until an input of it changes."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

kova, fixture, scratch = sys.argv[1], Path(sys.argv[2]), Path(sys.argv[3])
# By path: a `cc` first on PATH can be a compiler cache, whose own stale clock this would read.
drivers = [p for p in ('/usr/bin/gcc', '/usr/bin/clang') if os.path.exists(p)]
assert drivers, 'no C compiler in /usr/bin'


class Checkout:
    def __init__(self, root, name, cc):
        self.cache, self.dir = root / 'cache', root / name
        self.env = dict(os.environ, CC=cc, XDG_CACHE_HOME=str(self.cache))
        shutil.copytree(fixture, self.dir)

    def objects(self):
        return {p.name for p in (self.cache / 'kova/obj').glob('*.o')}

    def run(self):
        """The program's lines, and how many objects the build added to the cache."""
        before = self.objects()
        done = subprocess.run([kova, 'run', self.dir], env=self.env, capture_output=True, text=True)
        assert done.returncode == 0, done.stdout + done.stderr
        return done.stdout.splitlines(), len(self.objects() - before)


def products(root, cc, sources, *flags, release=False):
    """What a build of C sources in a new directory gives: its status, its output, its files."""
    pkg = root / 'plain'
    shutil.rmtree(pkg, ignore_errors=True)
    (pkg / 'src').mkdir(parents=True)
    (pkg / 'c').mkdir()
    (pkg / 'kova.toml').write_text('name = "plain"\nversion = "0.1.0"\n\n[c]\nsources = ["c/a.c"]\n')
    (pkg / 'c.h').write_text('int value(void);\n')
    (pkg / 'src/main.kova').write_text(MAIN)
    for name, text in sources.items():
        (pkg / 'c' / name).write_text(text)
    if 'old.h' in sources:
        subprocess.run([cc, '-O2' if release else '-O0', *GCH_FLAGS, 'old.h', '-o', 'v.h.gch'], cwd=pkg / 'c', check=True)
    env = dict(os.environ, CC=cc, XDG_CACHE_HOME=str(root / 'plain-cache'))
    tier = ['--release'] if release else []
    done = subprocess.run([kova, 'build', *tier, *flags, pkg], env=env, capture_output=True, text=True)
    files = {p.name: p.read_bytes() for p in (pkg / 'kova-out').rglob('*') if p.is_file()}
    return done.returncode, done.stdout + done.stderr, files


MAIN = """import c
import std
import std::stdout

#c(never_blocks)
fn main(io: std::Io) !std::IoError {
    try stdout::print("${c::value()}\\n", io)
}
"""
GCH_FLAGS = ['-fstack-clash-protection', '-ffp-contract=off', '-fPIC', '-pthread', '-w']
# The run that proves an object timeless must leave no mark in it, nor in what a user sees.
SAME = {
    'macros': {'a.c': '#define V 1\n#include <stdio.h>\nint value(void) { return V + __LINE__ + __COUNTER__; }\n'},
    'stdin': {'a.c': '__asm__(".section .rodata\\n.incbin \\"/dev/stdin\\"\\n.previous");\nint value(void) { return 1; }\n'},
    'error': {'a.c': '#warning seen\nint value(void) { int unused; return missing; }\n'},
    'clock error': {'a.c': 'int value(void) { return __TIME__ + missing; }\n'},
    # GCC takes the precompiled header in place of the one beside it.
    'precompiled': {'old.h': '#define V 1\n', 'v.h': '#define V 2\n', 'a.c': '#include "v.h"\nint value(void) { return V; }\n'},
}

for cc in drivers:
    root = scratch / Path(cc).name
    root.mkdir()
    one = Checkout(root, 'one', cc)
    (values, clock, stamp), added = one.run()
    assert values == '65 41' and added, (cc, values, added)
    time.sleep(1.1)
    os.utime(one.dir / 'vendor/stamp.c', (1e9, 1e9))
    (values, later, touched), added = one.run()
    # Nothing here writes `__TIME__` in one piece, and `clock.h` silences the warning about it.
    assert (values, added) == ('65 41', 0), (cc, values, added)
    assert later != clock, (cc, 'a compilation that read the clock was reused')
    assert touched != stamp, (cc, "a compilation that read its file's time was reused")

    # The same sources elsewhere: every object that can be reused is.
    two = Checkout(root, 'two', cc)
    lines, added = two.run()
    assert (lines[0], added) == ('65 41', 0), (cc, lines, added)

    # No dependency file lists what `.incbin` reads, and no source spells it.
    (two.dir / 'vendor/data.bin').write_text('B')
    assert two.run()[0][0] == '66 41', (cc, 'a changed .incbin file was missed')
    (two.dir / 'shared/value.h').write_text('#define VALUE 42\n')
    assert two.run()[0][0] == '66 42', (cc, 'a changed header was missed')
    # A header added beside the source hides the one read from the package's directory.
    (two.dir / 'vendor/shared').mkdir()
    (two.dir / 'vendor/shared/value.h').write_text('#define VALUE 43\n')
    assert two.run()[0][0] == '66 43', (cc, 'a header that hides another was missed')
    # The first checkout still has its own.
    assert one.run()[0][0] == '65 41', (cc, 'one checkout got the object of another')

    # A wrapper with the compiler's name, adding a header only where it compiles.
    wrapper = root / 'bin' / Path(cc).name
    wrapper.parent.mkdir()
    header = root / 'extra.h'
    header.write_text('#define VALUE_TEXT __TIME__\n')
    wrapper.write_text(f'#!/bin/sh\nfor a; do [ "$a" = -c ] && exec {cc} -include {header} "$@"; done\nexec {cc} "$@"\n')
    wrapper.chmod(0o755)
    (one.dir / 'shared/clock.c').write_text(
        '#ifndef VALUE_TEXT\n#define VALUE_TEXT "none"\n#endif\nconst char *clock_text(void) { return VALUE_TEXT; }\n')
    one.env['CC'] = str(wrapper)
    clock = one.run()[0][1]
    time.sleep(1.1)
    assert one.run()[0][1] not in (clock, 'none'), (cc, "a wrapper's compilation was reused")

    for name, sources in SAME.items():
        for release in (False, True):
            plain = products(root, cc, sources, '--no-cache', release=release)
            if name != 'stdin':  # Not every assembler reads a device.
                assert (plain[0] != 0) == ('error' in name), (cc, name, plain[1])
            if name == 'precompiled':
                program = root / 'plain/kova-out' / ('release' if release else 'dev') / 'plain'
                value = subprocess.run([program], capture_output=True, text=True).stdout
                assert value == ('1\n' if Path(cc).name == 'gcc' else '2\n'), (cc, release, value)
            # Twice: what is kept is the same too.
            for _ in range(2):
                kept = products(root, cc, sources, release=release)
                assert kept == plain, (cc, name, release, kept[:2], plain[:2])
    print(f'PASS {cc}')
