#!/usr/bin/env python3
"""Build one C input through the existing object cache and keep its replay record."""
import os
from pathlib import Path
import subprocess
import sys

def generate(work, kova, cc):
    package = work / 'package'
    (package / 'src').mkdir(parents=True)
    (package / "vendor").mkdir()
    (package / 'kova.toml').write_text('name = "trace_c"\nversion = "0.1.0"\n[c]\nsources = ["vendor/source.c"]\n')
    (package / 'src/main.kova').write_text('fn main() {}\n')
    (package / 'vendor/present.h').write_text('#define BASE 7\n')
    (package / 'vendor/source.c').write_text('''#include "present.h"
    #if __has_include("optional.h")
    #include "optional.h"
    #else
    #define OFFSET 0
    #endif
    int source_value(void) { return BASE + OFFSET; }
    ''')
    (work / 'tmp').mkdir()
    (work / 'out').mkdir()
    if sys.platform != 'linux' or not os.access(cc, os.X_OK):
        (work / 'skip').write_text(f'requires Linux and the installed driver {cc}')
        return

    (work / 'compiler').write_text(cc)
    env = dict(PATH='/usr/bin:/bin', CC=cc, HOME=str(work), XDG_CACHE_HOME=str(work / 'cache'), TMPDIR=str(work / 'tmp'))
    subprocess.run([kova, 'build', f'--out-dir={work / "out"}', package], env=env, check=True)
    records = list((work / 'cache/kova/obj').glob('*.deps'))
    if records:
        [record] = records
        (work / 'reference.deps').write_bytes(record.read_bytes())


into, kova = map(Path, sys.argv[1:])
drivers = [f'/usr/bin/{driver}' for driver in ('gcc', 'clang')]
for driver in drivers:
    generate(into / Path(driver).name, kova, driver)
if sys.platform == 'linux':
    cc = next((cc for cc in drivers if os.access(cc, os.X_OK)), None)
    if cc is not None:
        subprocess.run([cc, Path(__file__).with_name('probe.c'), '-o', into / 'probe'], check=True)
        broken = into / 'broken'
        broken.write_text('#!/dev/null/not-an-interpreter\n')
        broken.chmod(0o755)
