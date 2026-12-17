#!/usr/bin/python3
"""Observe the library seam without replacing any C compiler or linker result."""
import os
from pathlib import Path
import shutil
import subprocess
import sys


rows = Path(os.environ['LIBRARY_ROWS'])
tool = Path(sys.argv[0]).name
args = sys.argv[1:]
name = 'bridge_witness'
compile_source = tool != 'ar' and '-c' in args and '-MF' in args
if compile_source:
    source = Path(args[args.index('-c') + 1])
    stage = source.name
    output = args[args.index('-o') + 1]
    words = [('<object>' if w == output else '<depfile>' if w == args[args.index('-MF') + 1]
              else w) for w in args]
    if stage.endswith('.check.c'):
        shutil.copyfile(source, rows / f'{stage}.text')
elif tool == 'ar':
    stage = 'archive'
    words = args
elif '-E' in args and '-dD' in args:
    stage = 'reserve-' + Path(args[-1]).name
    words = args
elif '-r' in args or '-shared' in args:
    output = Path(args[args.index('-o') + 1])
    stage = {f'{name}-reached.o': 'reach', f'{name}-all.o': 'join', f'lib{name}.so': 'shared'}[output.name]
    words = args
    if stage == 'reach':
        shutil.copyfile(args[args.index('-o') + 2], rows / f'{name}.o')
else:
    os.execv(f'/usr/bin/{tool}', [f'/usr/bin/{tool}', *args])

if not compile_source or stage.endswith('.check.c'):
    # Source compiles may finish in either order, but all of them must finish
    # before reserving names, checking a side file or making the first join.
    if not all((rows / f'{src}.o').is_file() for src in ('root.c', 'step.c')):
        raise SystemExit(f'{stage}: library step started before package sources finished')
    with (rows / 'steps').open('ab') as log:
        log.write(os.fsencode(stage + '\n'))
with (rows / f'{stage}.argv').open('xb') as log:
    log.write(b'\0'.join(map(os.fsencode, [tool, *words, ''])))
ran = subprocess.run([f'/usr/bin/{tool}', *args])
if compile_source and ran.returncode == 0:
    (rows / f'{stage}.path').write_bytes(os.fsencode(output))
    shutil.copyfile(output, rows / f'{stage}.o')
raise SystemExit(ran.returncode)
