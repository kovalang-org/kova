#!/usr/bin/env python3
"""Write the private heap's names header, `vendor/mimalloc/kova_names.h`; `--check` only compares.

Hidden names are still global inside a static link, where a program's own mimalloc could clash
with them. Rename every global or weak definition from the Linux and macOS heap objects into
`kova__*` (`mi_malloc` is `kova__mi_malloc`). `build.zig` includes the header when compiling the
private heap beside the C allocator. Run this after changing `vendor/mimalloc`.
"""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tempfile

from std_c_names import defined_globals as elf_globals

ROOT = Path(__file__).resolve().parents[1]
HEAP = ROOT / 'vendor/mimalloc'
HEADER = HEAP / 'kova_names.h'
# The paths it reads, from the repository root: `test.py fast` runs it after a change to one.
READS = r'(?:vendor/mimalloc/|src/target\.zig$|tools/std_c_names\.py$)'
# The runtime's target: the oldest macOS Kova supports, as `src/target.zig` names it.
MACOS = 'aarch64-macos.' + re.search(r'^pub const macos_min = "(.+)";$', (ROOT / 'src/target.zig').read_text(), re.M)[1]
TARGETS = (MACOS, 'x86_64-linux-gnu.2.34', 'aarch64-linux-gnu.2.34')


def macho_globals(obj: bytes):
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


def compile_names(zig, target, tmp):
    out = Path(tmp) / f'{target}.o'
    argv = [zig, 'cc', '-target', target, '-c', '-O2', '-w', '-fPIC', '-fvisibility=hidden', '-DNDEBUG',
            f'-I{HEAP / "include"}', '-o', str(out), str(HEAP / 'src/static.c')]
    r = subprocess.run(argv, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f'heap_names: `{" ".join(argv)}` failed\n{r.stderr}')
    return (macho_globals if target == MACOS else elf_globals)(out.read_bytes())


def header():
    zig = shutil.which('zig') or sys.exit('heap_names: needs `zig` on the PATH')
    with tempfile.TemporaryDirectory(prefix='heap-names-') as tmp, ThreadPoolExecutor() as pool:
        found = set().union(*pool.map(lambda target: compile_names(zig, target, tmp), TARGETS))
    names = sorted(n for n in found if not n.startswith('kova_'))
    lines = [
        '// Generated from mimalloc\'s sources by tools/heap_names.py: do not edit.',
        '// Each name they define is renamed into `kova__*`, so a program\'s own C or a library may',
        '// define it too. The runtime compiles its private heap with this header first.',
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
