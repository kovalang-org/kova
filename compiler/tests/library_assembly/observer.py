#!/usr/bin/python3
"""Observe actual C tools at the library seam, leaving their launches intact."""
import os
from pathlib import Path
import shutil
import sys


name = 'assembly_witness'
work = Path(os.environ['OBSERVE_LIBRARY'])
record = Path(os.environ['OBSERVE_ROWS'])
tool = Path(sys.argv[0]).name
args = sys.argv[1:]
reference = os.environ.get('OBSERVE_INPUTS') == '1'
inputs = work / 'inputs'
roles = {}


def role(word, label, capture=False):
    roles[word] = f'<{label}>'
    if reference and capture:
        dest = f'{name}.o' if label == 'kova' else label
        shutil.copyfile(word, inputs / dest)


stage = None
if tool == 'ar':
    stage = 'archive'
    role(args[1], 'archive')
    role(args[2], Path(args[2]).name)
elif '-r' in args or '-shared' in args:
    after = args.index('-o') + 1
    out, *objects = args[after:]
    base = Path(out).name
    if base == f'{name}-reached.o':
        stage = 'reach'
        if reference:
            own, runtime, *standard = objects
            if Path(own).name != f'{name}.o' or not Path(runtime).name.endswith('-library.o'):
                raise SystemExit(f'not the expected library object and runtime: {objects}')
            role(own, 'kova', True)
            role(runtime, 'runtime', True)
            if len(standard) != (work.name == 'mixed'):
                raise SystemExit(f'{work.name}: unexpected std inputs: {standard}')
            for path in standard:
                role(path, 'std-math', True)
        role(out, base)
    elif base == f'{name}-all.o':
        stage = 'join'
        if reference:
            reached, source = objects
            if Path(reached).name != f'{name}-reached.o':
                raise SystemExit(f'package join did not take reached object first: {objects}')
            role(source, 'source', True)
        role(out, base)
    elif base == f'lib{name}.so':
        stage = 'shared'
        role(out, 'shared')
    for word in objects:
        if Path(word).name in (f'{name}-reached.o', f'{name}-all.o'):
            role(word, Path(word).name)
        if Path(word).parent == inputs:
            label = 'kova' if Path(word).name == f'{name}.o' else Path(word).name
            role(word, label)

if stage is not None:
    with (record / 'steps').open('a') as rows:
        rows.write(stage + '\n')
    (record / f'{stage}.argv').write_bytes(b'\0'.join(map(os.fsencode, [tool, *(roles.get(w, w) for w in args)])))
    if stage == os.environ.get('REFUSE_STAGE'):
        Path(args[1] if stage == 'archive' else out).write_text('partial library\n')
        print(f'{stage} attempted')
        print(f'{stage} refused', file=sys.stderr)
        raise SystemExit(43)

os.execv(f'/usr/bin/{tool}', [f'/usr/bin/{tool}', *args])
