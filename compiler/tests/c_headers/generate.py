#!/usr/bin/env python3
"""Write `dep_header` into the given directory: a program and a local path dependency, each with a `c.h` its files
name macros and functions of, so a recorded build holds a dependency's header row (`scales@1.2.0/c.h`)."""

from pathlib import Path
import sys

FILES = {
    'kova.toml': 'name = "app"\nversion = "0.1.0"\n\n[deps]\nscales = { path = "local/scales" }\n',
    'c.h': '#define SCALE 3\nstatic inline int twice(int n) { return 2 * n; }\n',
    'src/main.kova': 'import c\nimport scales\n\n#c(never_blocks)\nfn main() {\n'
                     '    let n: i64 = i64(c::twice(c::SCALE)) + scales::weight()\n'
                     '    if n != 13 {\n        panic("wrong")\n    }\n}\n',
    'local/scales/kova.toml': 'name = "scales"\nversion = "1.2.0"\n',
    'local/scales/c.h': '#define WEIGHT 7\n',
    'local/scales/src/scales.kova': 'import c\n\npub fn weight() i64 {\n    return c::WEIGHT\n}\n',
}

for name, text in FILES.items():
    path = Path(sys.argv[1], 'dep_header', name)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
