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
`src/c_build/std_objects.kova` for the system C compiler, tools/build_runtime.py,
tools/build_darwin.py and tools/gate/std_objects.py for the shipped libraries.

The names are those each source defines, global or weak, compiled by Clang for x86-64 and AArch64
Linux, whose sources differ by processor (the Vale assembly is x86-64's). The C library headers are
those of the pinned musl kits (vendor/runtime), so the host needs no cross headers and doesn't
change the result.
The same objects give the source closure of each entry point, written to kova.toml.
A C file or header under `lib/std`, or a source of its `kova.toml`, that is in no such directory fails the
run: `kova` builds `std`'s C by module. A header two modules share is in one of them.
Run it after changing `std`'s C or its `kova.toml`; `test.py fast` runs `--check`, which fails
on a header or closure that is not what this would write.
"""

from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import re
import struct
import subprocess
import sys
import tarfile
import tempfile
import tomllib

import build_runtime

ROOT = Path(__file__).resolve().parents[1]
STD = ROOT / 'lib/std'
# The paths it reads, from the repository root: `test.py fast` runs it after a change to one.
READS = r'(?:lib/std/(?:.*\.(?:c|h|S|inc)|kova\.toml)$|vendor/runtime/|tools/build_runtime\.py$)'


def modules():
    return sorted(str(p.parent.relative_to(STD)) for p in STD.rglob('c.h'))


def owner(mods, source):
    best = None
    for m in mods:
        if source.startswith(m + '/') and (best is None or len(m) > len(best)):
            best = m
    return best


def strays(mods, files, sources):
    """The C of `std` that no module of MODS holds: of FILES, paths under `lib/std`, and of the manifest's SOURCES."""
    c = {f for f in files if f != 'kova.toml' and re.match(READS, f'lib/std/{f}')}
    return sorted(f for f in c.union(sources) if owner(mods, f) is None)


def c_sources():
    return tomllib.loads((STD / 'kova.toml').read_text())['c']['sources']


def header_name(module):
    return module.replace('/', '_') + '_names.h'


def symbols(obj: bytes):
    """The names an ELF64 little-endian relocatable defines and references."""
    if obj[:4] != b'\x7fELF' or obj[4] != 2 or obj[5] != 1:
        raise ValueError('not an ELF64 little-endian object')
    shoff, = struct.unpack_from('<Q', obj, 0x28)
    shentsize, shnum = struct.unpack_from('<HH', obj, 0x3a)
    sections = [struct.unpack_from('<IIQQQQIIQQ', obj, shoff + i * shentsize) for i in range(shnum)]
    defined, undefined = set(), set()
    for _, kind, _, _, off, size, link, _, _, entsize in sections:
        if kind != 2:  # SHT_SYMTAB
            continue
        stroff = sections[link][4]
        for at in range(off, off + size, entsize):
            name, info, _, shndx = struct.unpack_from('<IBBH', obj, at)
            if info >> 4 in (1, 2) and name:
                end = obj.index(b'\0', stroff + name)
                (defined if shndx else undefined).add(obj[stroff + name:end].decode())
    return defined, undefined


def defined_globals(obj: bytes):
    return symbols(obj)[0]


def closures(ident, objects):
    """One row per distinct closure. Keep every provider across both targets.

    The names header renames exactly this set of definitions, so references
    outside it are system imports. The driver checks the actual joined object's
    namespace too, before accepting a subset built with a different compiler.
    """
    providers = {}
    for source, (defined, _) in objects.items():
        for name in defined:
            providers.setdefault(name, set()).add(source)
    groups = {}
    for entry in sorted(providers):
        if not entry.startswith(f'kova_{ident}_'):
            continue
        todo = providers[entry].copy()
        seen = set()
        while todo:
            source = todo.pop()
            seen.add(source)
            for ref in objects[source][1]:
                if ref in providers:
                    todo.update(providers[ref] - seen)
                elif ref.startswith('kova_'):
                    # Unproven internal dependency: omit this entry's row so
                    # the driver takes the whole module, just as for old std.
                    seen.update(objects)
                    todo.clear()
                    break
        if len(seen) < len(objects):
            groups.setdefault(' '.join(sorted(seen)), []).append(entry)
    for sources, names in groups.items():
        yield f"# reach {' '.join(names)} : {sources}"


def linux_compilers(directory):
    """Clang's command line for each Linux target of the pinned musl kits, their headers unpacked in `directory`."""
    try:
        resources = subprocess.check_output(['clang', '--no-default-config', '-print-resource-dir'], text=True)
    except FileNotFoundError:
        sys.exit(f'{Path(sys.argv[0]).stem}: needs `clang` on the PATH')
    for triple, pin in build_runtime.PINS.items():
        kit = ROOT / build_runtime.bundle(triple)
        if build_runtime.digest(kit) != pin:
            sys.exit(f'wrong SHA-256: {kit}')
        with tarfile.open(kit) as archive:
            archive.extractall(directory, filter='data')
    headers = Path(resources.strip()) / 'include'
    return {triple: build_runtime.musl_cc(Path(directory), headers, triple) for triple in build_runtime.PINS}


def compile_object(argv, out):
    r = subprocess.run([*argv, '-o', out], capture_output=True, text=True)
    if r.returncode != 0:
        sys.exit(f'`{" ".join(map(str, argv))}` failed\n{r.stderr}')
    return out.read_bytes()


def compile_names(cc, source, includes, out):
    return symbols(compile_object([*cc, '-c', '-O0', '-w', *(f'-I{STD / d}' for d in includes), STD / source], out))


def headers():
    """Names headers and source closures, by path under `lib/std`."""
    mods = modules()
    sources = c_sources()
    by_module = {m: [s for s in sources if owner(mods, s) == m] for m in mods}
    jobs = []
    with tempfile.TemporaryDirectory(prefix='std-c-names-') as tmp, ThreadPoolExecutor() as pool:
        compilers = linux_compilers(tmp)
        for m, srcs in by_module.items():
            includes = sorted({str(Path(s).parent) for s in srcs})
            for t, cc in compilers.items():
                for k, s in enumerate(srcs):
                    out = Path(tmp) / f'{m.replace("/", "_")}-{t}-{k}.o'
                    jobs.append((s, pool.submit(compile_names, cc, s, includes, out)))
        found = {s: (set(), set()) for s in sources}
        for source, job in jobs:
            for names, part in zip(found[source], job.result()):
                names.update(part)
    out = {}
    reach = []
    for m in mods:
        ident = m.replace('/', '_')
        objects = {s: found[s] for s in by_module[m]}
        reach.extend(closures(ident, objects))
        names = set().union(*(defined for defined, _ in objects.values()))
        renamed = sorted(n for n in names if not n.startswith((f'kova_{ident}_', f'kova__{ident}_')))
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
    marker = '# Generated C source closures: do not edit.'
    manifest = (STD / 'kova.toml').read_text().replace(marker + '\n', '')
    kept = [line for line in manifest.splitlines() if not line.startswith('# reach ')]
    out['kova.toml'] = '\n'.join(['\n'.join(kept).rstrip(), '', marker, *reach, ''])
    return out


def main(argv):
    check = argv[1:] == ['--check']
    if argv[1:] and not check:
        sys.exit('usage: std_c_names.py [--check]')
    if stray := strays(modules(), (p.relative_to(STD).as_posix() for p in STD.rglob('*') if p.is_file()), c_sources()):
        print("C of std in no module (move it into a module's directory, one with a `c.h`; another module's C can "
              'include it from there):', *(f'lib/std/{p}' for p in stray), sep='\n  ', file=sys.stderr)
        return 1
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
        print('std C names or source closures out of date (run `python3 tools/std_c_names.py`):', *(f'lib/std/{p}' for p in stale),
              sep='\n  ', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
