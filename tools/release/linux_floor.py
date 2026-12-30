"""Check the installed Linux compiler and its libraries on glibc 2.34."""
import argparse
import os
from pathlib import Path
import platform
import re
import subprocess


MACHINES = {'x86_64': 'Advanced Micro Devices X86-64', 'aarch64': 'AArch64'}
LOADERS = {'x86_64': '/lib64/ld-linux-x86-64.so.2', 'aarch64': '/lib/ld-linux-aarch64.so.1'}
SYSTEM = dict(PATH='/usr/bin', LC_ALL='C')


def inspect(path, *, compiler=False, cross=None):
    host = platform.machine()
    loader = LOADERS[host]
    libraries = {'libc.so.6', 'libm.so.6', Path(loader).name}
    # GNU readelf visits each member of a static archive. Include the symbol
    # tables: a relocatable object can already carry a .symver requirement.
    result = subprocess.run(['readelf', '-WhldVsn', path], capture_output=True, text=True, env=SYSTEM, check=True)
    text = result.stdout
    types = re.findall(r'^\s*Type:\s+(\w+)', text, re.M)
    if result.stderr or not types or re.search(r'x86 ISA needed:.*x86-64-v', text):
        raise ValueError(f'{path}: invalid or non-baseline ELF: {result.stderr}')
    # Only the written musl and Android kits can contain objects for the other CPU.
    arch = cross or host
    machines = re.findall(r'^\s*Machine:\s+(.+)$', text, re.M)
    if machines != [MACHINES[arch]] * len(types) or (cross and set(types) != {'REL'}):
        raise ValueError(f'{path}: expected {arch} ELF objects')
    requirements = set(re.findall(r'\bName: (\S+)\s+Flags:', text))
    # readelf -Ws: Num: Value Size Type Bind Vis Ndx Name. A .symver
    # alias can be defined in an archive member, not just imported (UND).
    # FILE entries are source paths, which can contain package@version.
    symbols = re.findall(r'^\s*\d+:[ \t]+(?:\S+[ \t]+){2}(?!FILE\b)(?:\S+[ \t]+){4}[^@\s]+@+(\S+)', text, re.M)
    versions = requirements.union(symbols)
    floor = ()
    for version in sorted(versions):
        match = re.fullmatch(r'GLIBC_(\d+\.\d+(?:\.\d+)?)', version)
        if not match or (number := tuple(map(int, match[1].split('.')))) > (2, 34):
            raise ValueError(f'{path}: unsupported symbol version {version}')
        floor = max(floor, number)
    needed = set(re.findall(r'\(NEEDED\).*?\[(.*?)\]', text))
    if needed - libraries or re.search(r'\((RPATH|RUNPATH|AUDIT|DEPAUDIT|FILTER|AUXILIARY)\)', text):
        raise ValueError(f'{path}: unexpected dynamic dependencies: {sorted(needed)}')
    if set(types) == {'REL'} and not compiler and path.suffix != '.so':
        if needed or versions:
            raise ValueError(f'{path}: expected independent relocatable objects')
        print(f'{path}: {len(types)} relocatable, no glibc dependencies')
        return
    interp = re.findall(r'Requesting program interpreter: (.*?)\]', text)
    if (types not in (['DYN'], ['EXEC']) or
            interp != ([loader] if compiler else []) or (compiler and not needed) or (needed and not requirements)):
        raise ValueError(f'{path}: expected a linked Linux {host} image')
    if not needed:
        if versions or re.search(r'\bUND[ \t]+\S', text):
            raise ValueError(f'{path}: imports without dependencies')
        print(f'{path}: self-contained')
        return
    print(f'{path}: {sorted(needed)}, GLIBC_{".".join(map(str, floor))}')
    # Use the loader like ldd -r, without its warnings for non-executable
    # libraries. Check the output: even unresolved symbols can exit zero.
    env = dict(SYSTEM, LD_TRACE_LOADED_OBJECTS='1', LD_WARN='yes', LD_BIND_NOW='yes')
    links = subprocess.check_output([loader, path], stderr=subprocess.STDOUT, text=True, env=env)
    print(links, end='')
    resolved = {Path(line.split()[0]).name for line in links.splitlines()}
    if not needed <= resolved <= libraries | {'linux-vdso.so.1'} or 'not found' in links:
        raise ValueError(f'{path}: unresolved or unexpected dependency: {links}')


def check(install, reader):
    if os.confstr('CS_GNU_LIBC_VERSION') != 'glibc 2.34':
        raise ValueError('run the release check on glibc 2.34')
    inspect(reader)
    inspect(install / 'kova', compiler=True)
    runtime = install / 'kova-runtime'
    if not runtime.is_dir():
        raise ValueError(f'missing runtime: {runtime}')
    # An object can have no versioned imports and still require newer headers.
    receipts = runtime / f'std-pie/{platform.machine()}-linux-gnu/receipts'
    if not receipts.read_bytes().startswith(b'glibc-2.34\n'):
        raise ValueError('expected std PIE members built with glibc 2.34 headers')
    kits = {runtime / f'{arch}-linux-musl': arch for arch in MACHINES}
    foreign = {runtime / 'aarch64-macos', *(runtime / f'{arch}-windows' for arch in MACHINES)}
    pie = {runtime / 'std-pie' / kit.name: arch for kit, arch in kits.items()}
    kits.update({runtime / f'{arch}-linux-android29': arch for arch in MACHINES})
    for path in sorted(install.rglob('*')):
        if not path.is_file() or path == install / 'kova':
            continue
        with path.open('rb') as stream:
            header = stream.read(8)
        if header == b'\0asm\x01\0\0\0' and path.parent == runtime / 'browser-wasm':
            continue  # WebAssembly objects also end in .o, but readelf cannot inspect them.
        if header == b'!<arch>\n' and path.parent in foreign:
            continue  # Mach-O and COFF cross-link inputs, checked by their builders.
        if header.startswith(b'\x7fELF') or header == b'!<arch>\n' or path.suffix in {'.o', '.a', '.so'}:
            cross = kits.get(path.parent) or next((arch for root, arch in pie.items() if path.is_relative_to(root)), None)
            inspect(path, cross=cross)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('install', type=Path)
    parser.add_argument('reader', type=Path)
    args = parser.parse_args()
    check(args.install.resolve(), args.reader.resolve())
