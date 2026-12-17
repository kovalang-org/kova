#!/usr/bin/env python3
"""Record a checked library and the actual C header the same build publishes."""

import os
from pathlib import Path
import shutil
import subprocess
import sys

into, root, kova = map(Path, sys.argv[1:])
cases = ('export_const', 'export_handles', 'export_slices', 'c_library_io', 'c_ring')
for case in cases:
    work = into / case
    outputs = work / 'outputs'
    outputs.mkdir(parents=True)
    package = shutil.copytree(root / 'tests/cases/c-abi' / case, work / 'input',
                              ignore=shutil.ignore_patterns('kova-out'))
    libs = []
    if case == 'export_slices':
        libs = ['m']
        manifest = package / 'kova.toml'
        manifest.write_text(manifest.read_text() + '\n[c]\nlibs = ["m"]\n')
    fixtures = work / 'fixtures'
    fixtures.mkdir()
    env = {k: v for k, v in os.environ.items() if not k.startswith('KOVA_INTERNAL_')}
    env.update(XDG_CACHE_HOME=str(into / 'cache'), KOVA_INTERNAL_SEAM_FIXTURES=str(fixtures),
               KOVA_INTERNAL_CHECKED_BODIES=str(fixtures / 'bodies.tsv'),
               KOVA_INTERNAL_CORE_GRAPHS=str(fixtures / 'graphs.tsv'),
               KOVA_INTERNAL_CORE_GRAPH_ROWS=str(fixtures / 'graphs.rows'))
    subprocess.run([kova, 'build', f'--out-dir={outputs}', package], env=env, check=True)
    [header] = outputs.glob('*.h')
    [shared] = [p for p in outputs.iterdir() if p.suffix in ('.so', '.dylib')]
    (work / 'library').write_text('\n'.join([header.stem, shared.name, *libs]))
