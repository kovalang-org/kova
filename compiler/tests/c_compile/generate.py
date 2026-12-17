#!/usr/bin/env python3
"""Build the reference C sources with a native recorder in front of GCC."""

import os
from pathlib import Path
import platform
import subprocess
import sys


def build(root, kova, tools, broken):
    package = root / 'package'
    (package / 'src').mkdir(parents=True)
    (package / 'src/main.kova').write_text('fn main() {}\n')
    names = ('z_first.c', 'a_second.c')
    (package / 'kova.toml').write_text('name = "c_compile_sample"\nversion = "0.1.0"\n[c]\nsources = ["z_first.c", "a_second.c"]\n')
    for i, name in enumerate(names):
        text = f'#error selected_failure_{i}\n' if broken else f'int source_{i}(void) {{ return {i}; }}\n'
        # Unequal sizes separate source order from compile scheduling by size.
        (package / name).write_text(text + '\n' * (1024 * i))
    for folder in ('capture', 'zig-out', 'port-out', 'tmp'):
        (root / folder).mkdir()
    # Neither the empty entry nor the relative one may find a compiler in the source cwd.
    (package / 'source-tools').mkdir()
    for decoy in ('gcc', 'source-tools/gcc'):
        (package / decoy).symlink_to('/usr/bin/false')
    capture = root / 'capture'
    env = dict(PATH=f':source-tools:{tools}:/usr/bin:/bin', CC='gcc -g', HOME=str(root),
               TMPDIR=str(root / 'tmp'), RECORD_C_TOOL=str(capture), LC_ALL='fr_FR.UTF-8',
               PWD='/not-the-compile-directory', LANG='en_US.UTF-8')
    (root / 'environment').write_bytes(b'\0'.join(os.fsencode(f'{k}={v}') for k, v in env.items()))
    run = subprocess.run([kova, 'build', f'--out-dir={root / "zig-out"}', 'package'], env=env, cwd=root, capture_output=True)
    if run.returncode != int(broken):
        raise SystemExit(f'unexpected reference build status: {run.returncode}\n{run.stderr.decode(errors="replace")}')
    ref = root / 'reference'
    capture.rename(ref)
    capture.mkdir()
    if broken:
        # Package selection runs before the C compile boundary being compared.
        selection = os.fsencode(f'package c_compile_sample at {package.resolve()}\n')
        if not run.stderr.startswith(selection):
            raise SystemExit('unexpected package selection notice')
        diagnostic = run.stderr[len(selection):]
        (ref / 'first.stderr').write_bytes(diagnostic)
        (ref / 'bad.stderr').write_bytes(diagnostic + b'changed source-slot diagnostic\n')
    else:
        paths = {(ref / (name + '.path')).read_bytes(): name.encode() for name in names}
        link = (ref / 'link.argv').read_bytes().split(b'\0')
        order = [paths[word] for word in link if word in paths]
        if len(order) != len(names):
            raise SystemExit('reference link did not take all package objects')
        (ref / 'order').write_bytes(b'\0'.join(order))
        (ref / 'bad.order').write_bytes(b'\0'.join(reversed(order)))
        raw = (ref / (names[0] + '.argv')).read_bytes()
        (ref / 'bad.argv').write_bytes(raw + b'-DCHANGED\0')
        raw = (ref / (names[0] + '.env')).read_bytes()
        if b'LC_ALL=C\0' not in raw:
            raise SystemExit('reference environment did not capture the tool locale')
        (ref / 'bad.env').write_bytes(raw.replace(b'LC_ALL=C\0', b'LC_ALL=wrong\0'))
        raw = (ref / (names[0] + '.o')).read_bytes()
        (ref / 'bad.o').write_bytes(raw[:-1] + bytes([raw[-1] ^ 1]))


root, kova = map(Path, sys.argv[1:])
if sys.platform == 'linux' and platform.machine() == 'x86_64' and os.access('/usr/bin/gcc', os.X_OK):
    tools = root / 'tools'
    tools.mkdir(parents=True)
    subprocess.run(['/usr/bin/gcc', '-std=c17', '-Wall', '-Wextra', '-Werror',
                    Path(__file__).with_name('recorder.c'), '-o', tools / 'gcc'], check=True)
    build(root / 'success', kova, tools, False)
    build(root / 'both_bad', kova, tools, True)
