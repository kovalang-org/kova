#!/usr/bin/env python3
"""Write the macOS runtime heap's names header, `vendor/mimalloc/kova_names.h`; `--check` only compares.

On macOS the runtime links the bundled mimalloc as a heap of its own, beside `libSystem`'s `malloc`
(`lib/runtime/os/darwin/heap.h`). Compiled hidden, its names are still global inside a static link,
so a program's own C that links a mimalloc of its own would clash with them or, worse, bind to them.
The header renames every name mimalloc's amalgamation (`src/static.c`) defines, global or weak, into
`kova__*` (`mi_malloc` is `kova__mi_malloc`), so a runtime archive or library defines `kova_` names
alone; `build.zig` compiles the heap for macOS with it first, and the runtime calls the renamed
names. The names are those the pinned `zig cc` defines compiling it for arm64 macOS, read from the
Mach-O object's symbol table. Run it after changing `vendor/mimalloc`; `test.py fast` runs `--check`.
"""

from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
HEAP = ROOT / 'vendor/mimalloc'
HEADER = HEAP / 'kova_names.h'
# The paths it reads, from the repository root: `test.py fast` runs it after a change to one.
READS = r'(?:vendor/mimalloc/|src/target\.zig$)'
# The runtime's target: the oldest macOS Kova supports, as `src/target.zig` names it.
TARGET = 'aarch64-macos.' + re.search(r'^pub const macos_min = "(.+)";$', (ROOT / 'src/target.zig').read_text(), re.M)[1]


def defined_globals(obj: bytes):
    """The names a 64-bit little-endian Mach-O relocatable defines, global, weak or private extern."""
    magic, _, _, _, ncmds, _, _, _ = struct.unpack_from('<IiiIIIII', obj, 0)
    if magic != 0xfeedfacf:
        raise ValueError('not a 64-bit Mach-O object')
    at = 32
    names = set()
    for _ in range(ncmds):
        cmd, size = struct.unpack_from('<II', obj, at)
        if cmd == 0x2:  # LC_SYMTAB
            symoff, nsyms, stroff, _ = struct.unpack_from('<IIII', obj, at + 8)
            for k in range(nsyms):
                strx, kind, _, _, _ = struct.unpack_from('<IBBHQ', obj, symoff + 16 * k)
                if kind & 0x01 and kind & 0x0e == 0x0e:  # N_EXT, defined in a section (N_SECT)
                    end = obj.index(b'\0', stroff + strx)
                    names.add(obj[stroff + strx:end].decode().removeprefix('_'))
        at += size
    return names


def header():
    zig = shutil.which('zig') or sys.exit('heap_names: needs `zig` on the PATH')
    with tempfile.TemporaryDirectory(prefix='heap-names-') as tmp:
        out = Path(tmp) / 'heap.o'
        argv = [zig, 'cc', '-target', TARGET, '-c', '-O2', '-w', '-fvisibility=hidden', '-DNDEBUG',
                f'-I{HEAP / "include"}', '-o', str(out), str(HEAP / 'src/static.c')]
        r = subprocess.run(argv, capture_output=True, text=True)
        if r.returncode != 0:
            sys.exit(f'heap_names: `{" ".join(argv)}` failed\n{r.stderr}')
        names = sorted(n for n in defined_globals(out.read_bytes()) if not n.startswith('kova_'))
    lines = [
        '// Generated from mimalloc\'s sources by tools/heap_names.py: do not edit.',
        '// Each name they define is renamed into `kova__*`, so a program\'s own C or a library may',
        '// define it too. The macOS runtime compiles its heap with this header first.',
        *(f'#define {n} kova__{n}' for n in names),
    ]
    return '\n'.join(lines) + '\n'


def main(argv):
    check = argv[1:] == ['--check']
    if argv[1:] and not check:
        sys.exit('usage: heap_names.py [--check]')
    text = header()
    if HEADER.exists() and HEADER.read_text() == text:
        return 0
    if check:
        print('the heap\'s names header is out of date (run `python3 tools/heap_names.py`): '
              'vendor/mimalloc/kova_names.h', file=sys.stderr)
        return 1
    HEADER.write_text(text)
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
