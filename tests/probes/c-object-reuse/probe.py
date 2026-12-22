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
    print(f'PASS {cc}')
