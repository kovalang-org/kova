#!/usr/bin/env python3
"""Write the private heap's names header, `vendor/mimalloc/kova_names.h`; `--check` only compares.

Hidden names are still global inside a static link, where a program's own mimalloc could clash
with them. Rename every global or weak definition from the Linux, Windows and macOS heap objects
into `kova__*` (`mi_malloc` is `kova__mi_malloc`). The runtime builds include the header when
compiling the private heap beside the C allocator. Run this after changing `vendor/mimalloc`.

Clang compiles the Linux and Windows objects on any host, against the pinned headers of
`vendor/runtime`. The macOS object needs Apple's SDK, so only an arm64 Mac compiles it.
`heap_names_macos.json` keeps that result for the other hosts: the names macOS adds to the
others', for one content of `vendor/mimalloc` and one deployment target. When either changes,
`--check` fails until this runs on a Mac.
"""

from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
from pathlib import Path
import platform
import struct
import subprocess
import sys
import tempfile

import build_runtime
import build_windows
from macos_target import MACOS_MIN
from std_c_names import compile_object, defined_globals as elf_globals, linux_compilers

ROOT = Path(__file__).resolve().parents[1]
HEAP = ROOT / 'vendor/mimalloc'
HEADER = HEAP / 'kova_names.h'
MACOS = Path(__file__).with_name('heap_names_macos.json')
# The paths it reads, from the repository root: `test.py fast` runs it after a change to one.
READS = (r'(?:vendor/(?:mimalloc|runtime)/|src/target/target\.kova$|'
         r'tools/(?:(?:build_runtime|build_windows|macos_target|std_c_names)\.py|heap_names_macos\.json)$)')
FLAGS = ('-c', '-O2', '-w', '-fvisibility=hidden', '-DNDEBUG', f'-I{HEAP / "include"}', HEAP / 'src/static.c')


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


def coff_globals(obj: bytes):
    """The names a COFF object defines that C can: not a constant's, or a weak name's fallback's."""
    return {name for name in build_windows.Coff('heap.o', obj).external(True) if name.isidentifier()}


def cross_names():
    """The names of the Linux and Windows objects."""
    with tempfile.TemporaryDirectory(prefix='heap-names-') as tmp, ThreadPoolExecutor() as pool:
        headers = build_windows.unpack(tmp)
        compilers = [(triple, [*cc, '-fPIC'], elf_globals) for triple, cc in linux_compilers(tmp).items()]
        compilers += [(triple, build_windows.cc(headers, triple), coff_globals) for triple in build_windows.TRIPLES]
        objects = [(read, pool.submit(compile_object, [*cc, *FLAGS], Path(tmp) / f'{triple}.o'))
                   for triple, cc, read in compilers]
        return set().union(*(read(o.result()) for read, o in objects))


def heap_digest():
    """The content of every file the compiler can read, by path: not the header this writes, nor the notes."""
    files = build_runtime.tree(HEAP / 'src') | {f'include/{k}': v for k, v in build_runtime.tree(HEAP / 'include').items()}
    return hashlib.sha256(json.dumps(files, sort_keys=True).encode()).hexdigest()


def macos_record(others):
    """What compiling for macOS on this Mac adds to the other systems' names."""
    clang = ['xcrun', '--sdk', 'macosx', 'clang']
    with tempfile.TemporaryDirectory(prefix='heap-names-') as tmp:
        clang_macos = [*clang, f'--target=arm64-apple-macos{MACOS_MIN}', '-fPIC', *FLAGS]
        names = macho_globals(compile_object(clang_macos, Path(tmp) / 'macos.o'))
    version = subprocess.check_output([*clang, '--version'], text=True).splitlines()[0]
    return dict(mimalloc=heap_digest(), macos=MACOS_MIN, compiler=version, names=sorted(names - others))


def macos_names(others, check):
    """The names to add for macOS: this Mac's, or those recorded for these sources."""
    record = json.loads(MACOS.read_text())
    if (platform.system(), platform.machine()) == ('Darwin', 'arm64'):
        fresh = macos_record(others)
        # Another version of Apple's compiler alone does not make the record stale.
        if any(fresh[key] != record[key] for key in ('mimalloc', 'macos', 'names')):
            if check:
                sys.exit(f'heap_names: {MACOS.name} is out of date (run `python3 tools/heap_names.py` on this Mac)')
            MACOS.write_text(json.dumps(fresh, indent=2) + '\n')
        return fresh['names']
    if (record['mimalloc'], record['macos']) != (heap_digest(), MACOS_MIN):
        sys.exit('heap_names: vendor/mimalloc or the macOS deployment target changed since the macOS names were '
                 'recorded; run `python3 tools/heap_names.py` on an arm64 Mac')
    return record['names']


def header(check):
    found = cross_names()
    found |= set(macos_names(found, check))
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
    text = header(check)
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
