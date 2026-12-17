#!/usr/bin/env python3
"""Capture the pre-join inputs and final products of an actual library build."""
import os
from pathlib import Path
import shutil
import subprocess
import sys


root, kova = map(Path, sys.argv[1:])
tools = root / 'tools'
tools.mkdir(parents=True)
for tool in ('gcc', 'ar'):
    dest = tools / tool
    shutil.copyfile(Path(__file__).with_name('observer.py'), dest)
    dest.chmod(0o755)

for key in ('plain', 'mixed'):
    work = root / key
    for folder in ('package/src/api', 'inputs', 'fixtures', 'tmp', 'ref', 'actual', 'port-tmp',
                   'refused-archive', 'refused-archive-tmp', 'refused-shared', 'refused-shared-tmp'):
        (work / folder).mkdir(parents=True)
    pkg = work / 'package'
    manifest = 'name = "assembly_witness"\nversion = "0.1.0"\npublic = ["api"]\n'
    source = 'export fn assembly_call(x: f64) f64 {\n    return x + 7.0\n}\n'
    flags = []
    if key == 'mixed':
        manifest += '\n[c]\nsources = ["whole.c"]\nlibs = ["m", "pthread"]\n'
        source = 'import std::math\n\n' + source.replace('x + 7.0', 'math::sin(x)')
        # Keep relocations into localized definitions, a constructor and a
        # definition in an otherwise unreferenced section of the package C.
        (pkg / 'whole.c').write_text('''\
int count = 2;
__attribute__((weak, visibility("default"))) int addend(void) { return count; }
static void __attribute__((constructor)) start(void) { count += addend(); }
int unused_whole_section(void) { return count; }
''')
        flags.append('--release')
    (pkg / 'kova.toml').write_text(manifest)
    (pkg / 'src/api/api.kova').write_text(source)
    fixtures = work / 'fixtures'
    env = dict(PATH=f'{tools}:/usr/bin:/bin', CC=f'{tools}/gcc -pipe', HOME=str(work),
               TMPDIR=str(work / 'tmp'), LC_ALL='C', OBSERVE_LIBRARY=str(work),
               OBSERVE_ROWS=str(work / 'ref'), OBSERVE_INPUTS='1',
               KOVA_INTERNAL_NO_STD_PACK='1', KOVA_INTERNAL_SEAM_FIXTURES=str(fixtures),
               KOVA_INTERNAL_CHECKED_BODIES=str(fixtures / 'bodies.tsv'),
               KOVA_INTERNAL_CORE_GRAPHS=str(fixtures / 'graphs.tsv'),
               KOVA_INTERNAL_CORE_GRAPH_ROWS=str(fixtures / 'graphs.rows'))
    built = subprocess.run([kova, 'build', *flags, f'--out-dir={work / "ref"}', pkg],
                           env=env, capture_output=True)
    if built.returncode or not (work / 'fixtures/core-0.ksc').is_file():
        raise SystemExit(f'{key}: no reference library/checked input: {built}')
    archive = work / 'ref/libassembly_witness.a'
    (work / 'ref/member.o').write_bytes(subprocess.check_output(['/usr/bin/ar', 'p', archive]))
