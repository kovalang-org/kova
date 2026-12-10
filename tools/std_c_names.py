#!/usr/bin/env python3
"""Write each `std` module's names header, `lib/std/<module>/<id>_names.h`; `--check` only compares.

A module of `std` with C (a directory under `lib/std` that holds a `c.h`) exports the functions of
its `c.h`, named `kova_<id>_*` (`<id>`: the module's path, `/` as `_`). Everything else its sources
define, HACL*'s, Monocypher's or the Vale assembly's names, is renamed by the header into
`kova__<id>_*`, the module's own namespace (where a source names its own, as `std::math`'s musl and
mlkem-native's configured prefix, it needs no renaming), so that a program's or a library's own C, another module's
or the C library can define the same name and each side keeps its own, in every link: a static
one, an archive's, a shared library's, on every system, with no tool run on the objects after
they are compiled. The header also gives `c.h`'s functions default visibility, the rest being
compiled hidden, so a shared library of the module exports those alone.

Every compile of the module's sources, C and assembly (`.S`, preprocessed), takes the header
first, `--include=<id>_names.h`, with the module's directory on the include path:
`src/std_c.zig` for the system C compiler, `build.zig` for the shipped libraries.

The names are those each source defines, global or weak, compiled by the pinned `zig cc` for
x86-64 and AArch64 Linux, whose sources differ by processor (the Vale assembly is x86-64's).
Run it after changing `std`'s C or its `kova.toml`; `test.py fast` runs `--check`, which fails
on a header that isn't what this would write.
"""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[1]
STD = ROOT / 'lib/std'
# The paths it reads, from the repository root: `test.py fast` runs it after a change to one.
READS = r'lib/std/(?:.*\.(?:c|h|S|inc)|kova\.toml)$'
TARGETS = ('x86_64-linux-gnu', 'aarch64-linux-gnu')


def modules():
    return sorted(str(p.parent.relative_to(STD)) for p in STD.rglob('c.h'))


def owner(mods, source):
    best = None
    for m in mods:
        if source.startswith(m + '/') and (best is None or len(m) > len(best)):
            best = m
    return best


def header_name(module):
    return module.replace('/', '_') + '_names.h'


def defined_globals(obj: bytes):
    """The names an ELF64 little-endian relocatable defines, global or weak."""
    if obj[:4] != b'\x7fELF' or obj[4] != 2 or obj[5] != 1:
        raise ValueError('not an ELF64 little-endian object')
    shoff, = struct.unpack_from('<Q', obj, 0x28)
    shentsize, shnum = struct.unpack_from('<HH', obj, 0x3a)
    sections = [struct.unpack_from('<IIQQQQIIQQ', obj, shoff + i * shentsize) for i in range(shnum)]
    names = set()
    for _, kind, _, _, off, size, link, _, _, entsize in sections:
        if kind != 2:  # SHT_SYMTAB
            continue
        stroff = sections[link][4]
        for at in range(off, off + size, entsize):
            name, info, _, shndx = struct.unpack_from('<IBBH', obj, at)
            if info >> 4 in (1, 2) and shndx != 0:
                end = obj.index(b'\0', stroff + name)
                names.add(obj[stroff + name:end].decode())
    return names


def compile_names(zig, target, source, includes, out):
    argv = [zig, 'cc', '-target', target, '-c', '-O0', '-w', *(f'-I{STD / d}' for d in includes),
            '-o', str(out), str(STD / source)]
    r = subprocess.run(argv, capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f'std_c_names: `{" ".join(argv)}` failed\n{r.stderr}')
    return defined_globals(out.read_bytes())


def headers():
    """Each module's header text, by its path under `lib/std`."""
    zig = shutil.which('zig') or sys.exit('std_c_names: needs `zig` on the PATH')
    mods = modules()
    sources = tomllib.loads((STD / 'kova.toml').read_text())['c']['sources']
    by_module = {m: [s for s in sources if owner(mods, s) == m] for m in mods}
    jobs = []
    with tempfile.TemporaryDirectory(prefix='std-c-names-') as tmp, ThreadPoolExecutor() as pool:
        for m, srcs in by_module.items():
            includes = sorted({str(Path(s).parent) for s in srcs})
            for t in TARGETS:
                for k, s in enumerate(srcs):
                    out = Path(tmp) / f'{m.replace("/", "_")}-{t}-{k}.o'
                    jobs.append((m, pool.submit(compile_names, zig, t, s, includes, out)))
        found = {m: set() for m in mods}
        for m, job in jobs:
            found[m] |= job.result()
    out = {}
    for m in mods:
        ident = m.replace('/', '_')
        renamed = sorted(n for n in found[m] if not n.startswith((f'kova_{ident}_', f'kova__{ident}_')))
        lines = [
            f'// Generated from the sources of std::{m.replace("/", "::")}: do not edit.',
            f'// Each name they define outside `kova_{ident}_*`, the functions of `c.h`, is renamed into',
            f'// `kova__{ident}_*`, so a program\'s own C, another module\'s or the C library can define it',
            '// too. `c.h`\'s functions are the only ones with default visibility. Every C and assembly',
            '// source of the module is compiled with this header first.',
            *(f'#define {n} kova__{ident}_{n}' for n in renamed),
            '#ifndef __ASSEMBLER__',
            '#pragma GCC visibility push(default)',
            '#include "c.h"',
            '#pragma GCC visibility pop',
            '#endif',
        ]
        out[f'{m}/{header_name(m)}'] = '\n'.join(lines) + '\n'
    return out


def main(argv):
    check = argv[1:] == ['--check']
    if argv[1:] and not check:
        sys.exit('usage: std_c_names.py [--check]')
    stale = []
    for path, text in headers().items():
        file = STD / path
        if file.exists() and file.read_text() == text:
            continue
        if check:
            stale.append(path)
        else:
            file.write_text(text)
    if stale:
        print('std C names headers out of date (run `python3 tools/std_c_names.py`):', *(f'lib/std/{p}' for p in stale),
              sep='\n  ', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
