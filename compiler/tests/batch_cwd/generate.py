"""Record the Zig batch rows and show why a rooted package is not enough."""

import json
import os
from pathlib import Path
import subprocess
import sys


def main(kova, root):
    header = 'batch_row.h'
    for name in 'abc':
        package = root / name
        (package / 'src').mkdir(parents=True)
        (package / 'inc').mkdir()
        (package / 'kova.toml').write_text(f'name = "probe_{name}"\nversion = "0.1.0"\n')
        macro = f'ROW_{name.upper()}'
        (package / 'src/value.kova').write_text(f'import c\n\npub fn value() i32 {{\n    return c::{macro}\n}}\n')
        (package / 'c.h').write_text(f'#include <{header}>\n')
        (package / 'inc' / header).write_text('#error deliberate failed row\n' if name == 'b' else f'#define {macro} 42\n')
    (root / 'inc').mkdir()
    (root / 'inc' / header).write_text('#error parent cwd leaked\n')

    env = dict(os.environ, CPATH='inc', XDG_CACHE_HOME=str(root / 'cache'), HOME=str(root / 'home'), LC_ALL='C')
    for key in ('C_INCLUDE_PATH', 'KOVA_TRACE_C_HEADER'):
        env.pop(key, None)

    def check(*args, cpath='inc', cwd=root, data=None):
        return subprocess.run([kova, 'check', *args], cwd=cwd, env=dict(env, CPATH=cpath), input=data,
                              capture_output=True, timeout=30)

    batch = check('--internal-check-batch', 'a', 'b', 'c', data=b'\n' * 3)
    rows = [json.loads(line) for line in batch.stdout.splitlines()]
    if batch.returncode or batch.stderr or [r['status'] for r in rows] != [0, 1, 0]:
        raise SystemExit(f'unexpected Zig batch: {batch!r}')
    for name, row in zip('abc', rows):
        alone = check('.', cwd=root / name)
        if (alone.returncode, alone.stdout, alone.stderr) != (row['status'], row['output'].encode(), b''):
            raise SystemExit(f'Zig child cwd differs for {name}: {alone!r}')

    rooted = check('a')
    rebased = check('b', cpath=str(root / 'b' / 'inc'))
    if rooted.returncode != 1 or b'parent cwd leaked' not in rooted.stdout:
        raise SystemExit(f'root-only control did not read the decoy: {rooted!r}')
    if rebased.returncode != 1 or b'error[c-left-out]' not in rebased.stdout:
        raise SystemExit(f'absolute CPATH control did not add a diagnostic: {rebased!r}')
    (root / 'zig.rows').write_bytes(batch.stdout)


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
