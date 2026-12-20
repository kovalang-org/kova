"""Check the installed Linux x86-64 compiler and its libraries on glibc 2.34."""
import argparse
import os
from pathlib import Path
import re
import subprocess


LOADER = '/lib64/ld-linux-x86-64.so.2'
LIBRARIES = {'libc.so.6', 'libm.so.6', Path(LOADER).name}
SYSTEM = dict(PATH='/usr/bin', LC_ALL='C')


def inspect(path, *, compiler=False):
    # GNU readelf visits each member of a static archive. Include the symbol
    # tables: a relocatable object can already carry a .symver requirement.
    result = subprocess.run(['readelf', '-WhldVsn', path], capture_output=True, text=True, env=SYSTEM, check=True)
    text = result.stdout
    types = re.findall(r'^\s*Type:\s+(\w+)', text, re.M)
    if result.stderr or not types or re.search(r'x86 ISA needed:.*x86-64-v', text):
        raise ValueError(f'{path}: invalid or non-baseline ELF: {result.stderr}')
    versions = set(re.findall(r'\bName: (\S+)\s+Flags:', text))
    versions.update(re.findall(r'\bUND[ \t]+[^@\s]+@+(\S+)', text))
    floor = ()
    for version in sorted(versions):
        match = re.fullmatch(r'GLIBC_(\d+\.\d+(?:\.\d+)?)', version)
        if not match or (number := tuple(map(int, match[1].split('.')))) > (2, 34):
            raise ValueError(f'{path}: unsupported symbol version {version}')
        floor = max(floor, number)
    needed = set(re.findall(r'\(NEEDED\).*?\[(.*?)\]', text))
    if needed - LIBRARIES or re.search(r'\((RPATH|RUNPATH|AUDIT|DEPAUDIT|FILTER|AUXILIARY)\)', text):
        raise ValueError(f'{path}: unexpected dynamic dependencies: {sorted(needed)}')
    if set(types) == {'REL'} and not compiler and path.suffix != '.so':
        if needed or versions:
            raise ValueError(f'{path}: expected independent relocatable objects')
        print(f'{path}: {len(types)} relocatable, no glibc dependencies')
        return
    interp = re.findall(r'Requesting program interpreter: (.*?)\]', text)
    if (types not in (['DYN'], ['EXEC']) or 'Advanced Micro Devices X86-64' not in text or
            interp != ([LOADER] if compiler else []) or (compiler and not needed) or (needed and not floor)):
        raise ValueError(f'{path}: expected a linked Linux x86-64 image')
    if not needed:
        if versions or re.search(r'\bUND[ \t]+\S', text):
            raise ValueError(f'{path}: imports without dependencies')
        print(f'{path}: self-contained')
        return
    print(f'{path}: {sorted(needed)}, GLIBC_{".".join(map(str, floor))}')
    # Use the loader like ldd -r, without its warnings for non-executable
    # libraries. Check the output: even unresolved symbols can exit zero.
    env = dict(SYSTEM, LD_TRACE_LOADED_OBJECTS='1', LD_WARN='yes', LD_BIND_NOW='yes')
    links = subprocess.check_output([LOADER, path], stderr=subprocess.STDOUT, text=True, env=env)
    print(links, end='')
    resolved = {Path(line.split()[0]).name for line in links.splitlines()}
    if not needed <= resolved <= LIBRARIES | {'linux-vdso.so.1'} or 'not found' in links:
        raise ValueError(f'{path}: unresolved or unexpected dependency: {links}')


def check(install, reader):
    if os.confstr('CS_GNU_LIBC_VERSION') != 'glibc 2.34':
        raise ValueError('run the release check on glibc 2.34')
    inspect(reader)
    inspect(install / 'kova', compiler=True)
    runtime = install / 'kova-runtime'
    if not runtime.is_dir():
        raise ValueError(f'missing runtime: {runtime}')
    for path in sorted(install.rglob('*')):
        if not path.is_file() or path == install / 'kova':
            continue
        with path.open('rb') as stream:
            header = stream.read(8)
        if header == b'!<arch>\n' and path.parent == runtime / 'aarch64-macos':
            continue  # Mach-O cross-link inputs, checked by the SDK transfer.
        if header.startswith(b'\x7fELF') or header == b'!<arch>\n' or path.suffix in {'.o', '.a', '.so'}:
            inspect(path)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('install', type=Path)
    parser.add_argument('reader', type=Path)
    args = parser.parse_args()
    check(args.install.resolve(), args.reader.resolve())
