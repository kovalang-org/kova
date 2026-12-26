#!/usr/bin/env python3
"""Build `kova.exe`, the compiler for Windows x86-64, on Linux or a Mac.

  python3 tools/windows_compiler.py DIR   # DIR/kova.exe and DIR/kova-runtime, in a new folder, and kova.map

This checkout's compiler writes the object (`$KOVA` names it; without it the bootstrap seed builds it). Its own C is
compiled as the runtime is (build_windows.py), and lld-link links both with the pinned C reader for Windows, the runtime,
the heap and `std`'s C. It takes Clang, lld and the pinned llvm-mingw, whose headers `kova` reads for Windows, and no
Windows SDK.

DIR can be moved whole. Its `kova-runtime` has what `check`, `fmt` and `doc` read: `std`, its declarations and the guides.
It has no runtime and no pack of `std`'s code, so this compiler builds no program.
"""

import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile
import tomllib

import build_windows
import cread
import llvm_mingw
import windows_lane  # also puts tools/gate on the path
import verify_switch

ROOT = build_windows.ROOT
TARGET = 'windows-x86_64'
# The import libraries of llvm-mingw for what the compiler's own C and the reader call beside a program of Kova's.
MORE = ('ucrtbase', 'kernel32', 'ntdll')
# Of its calls to the system, those that Windows has. `src/hosted/` runs code inside the compiler, which it doesn't yet.
TESTED = ['src/host']
# Subjects that Windows lacks leave some of `core/` without a caller.
C_FLAGS = ['-O2', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function', '-Wno-unknown-warning-option',
           '-Wno-unterminated-string-initialization']


def identify(kova):
    """Fills the compiler's ID in, as compiler_id.kova's `fill_compiler_id` does for one that is linked by itself."""
    image = kova.read_bytes()
    slots = [at for at in range(0, len(image) - 95, 4096) if image.startswith(b'Kova:compiler:v1Kova:content-id:' + bytes(64), at)]
    if len(slots) != 1:
        raise SystemExit(f'windows_compiler: {len(slots)} places for the compiler\'s ID in {kova}')
    name = hashlib.sha256(b'Kova linked compiler v1' + image).digest()
    with kova.open('r+b') as file:
        file.seek(slots[0] + 32)
        file.write(name * 2)
    return name


def install(kova, writer, env):
    """`kova-runtime` beside `kova`, sealed as a release's is, so that it can be moved."""
    assets = kova.with_name('kova-runtime')
    assets.mkdir()
    inputs = verify_switch.std_inputs(ROOT)
    # No runtime is in it to give the install its ID.
    name = identify(kova)
    env = dict(env, KOVA_SELFHOST_RUNTIME_ID=name.hex(), KOVA_SELFHOST_STD_SOURCE=str(ROOT / 'lib/std'))
    subprocess.run([writer, '--internal-std-prefix-image', assets / 'std-prefix.image', TARGET], cwd=ROOT, env=env, check=True)
    for pack in verify_switch.STD_ASSETS[1:]:
        (assets / pack).write_text('none for this target yet\n')
    (assets / 'commit').write_text(subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True))
    record = name + verify_switch.std_objects.std_digest(name, inputs['lib/std'])
    snapshot = assets / 'snapshot'
    for directory, files in inputs.items():
        for file, data in files.items():
            path = snapshot / directory / file.decode()
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
    (snapshot / 'inventory').write_bytes(verify_switch.inventory(assets, inputs, record))
    (assets / 'std.inputs').write_bytes(record)
    (snapshot / 'manifest').write_text(verify_switch.runtime_manifest(assets))
    verify_switch.bind_driver(kova, assets)
    verify_switch.pin_files(assets, snapshot, inputs, distribution=True)


class Linker:
    """Links an object of `kova`'s with the compiler's own C, the reader, the runtime, the heap and `std`'s C."""

    def __init__(self, scratch):
        self.scratch = scratch
        headers = build_windows.unpack(scratch)
        built = scratch / 'built'
        built.mkdir()
        build_windows.build(built, headers)
        clang = build_windows.cc(headers, build_windows.X64)
        self.parts = []
        for source in (*tomllib.loads((ROOT / 'kova.toml').read_text())['c']['sources'], build_windows.TLS):
            self.parts.append(scratch / f'{Path(source).stem}.o')
            build_windows.run([*clang, *C_FLAGS, '-c', source, '-o', self.parts[-1]], cwd=ROOT)
        self.parts += [
            cread.verified(ROOT, TARGET) / 'libkova_cread.a',
            *(built / build_windows.X64 / f'libkova-{name}.a' for name in ('runtime-release', 'std', 'heap', 'support')),
            *build_windows.import_libraries(built, scratch, {}),
            *(llvm_mingw.programs().parent / f'x86_64-w64-mingw32/lib/lib{name}.a' for name in MORE)]

    def link(self, code, out):
        # As Kova's linker does: 8 MiB for the first thread's stack, and no two functions made one. Sections on pages in the
        # file too, where the place for the compiler's ID is looked for.
        build_windows.lld_link('/nologo', '/nodefaultlib', '/subsystem:console', '/entry:kova_entry', '/stack:0x800000',
                               '/opt:ref,noicf', '/filealign:4096', f'/out:{out}', f'/map:{out.with_suffix(".map")}', code, *self.parts,
                               cwd=self.scratch)


def tests(kova, env, linker, out):
    """The unit tests of the compiler's calls to the system: a program for each folder, and its tests in its order, each with
    the panic it wants."""
    names = {}
    for folder in TESTED:
        code = linker.scratch / 'tests.obj'
        words = [kova, 'test', f'--target={TARGET}', '--release', folder]
        unlinked = dict(env, KOVA_INTERNAL_OBJECT=str(code), KOVA_INTERNAL_RUNNER='none')
        subprocess.run(words, cwd=ROOT, env=unlinked, check=True)
        listed = subprocess.run([*words, '--list'], cwd=ROOT, env=unlinked, check=True, stdout=subprocess.PIPE, text=True).stdout
        program = f'{folder.replace("/", "-")}-tests.exe'
        linker.link(code, out / program)
        panics = {}
        for file in (ROOT / folder).glob('*.test.kova'):
            panics |= re.findall(r'^test "(.*?)"(?:\s*\([^)]*\))? panics "(.*?)"', file.read_text(), re.M)
        names[program] = [(name, panics.get(name)) for name in (line.split(': ', 1)[1] for line in listed.splitlines())]
    (out / 'tests.json').write_text(json.dumps(names, indent=1))


def build(out, with_tests):
    out.mkdir(parents=True)
    out = out.absolute()
    with tempfile.TemporaryDirectory(dir=out) as scratch:
        scratch = Path(scratch)
        kova, env = windows_lane.compiler(scratch)
        code = scratch / 'kova.obj'
        env['CC'] = str(llvm_mingw.programs() / 'x86_64-w64-mingw32-clang')
        subprocess.run([kova, 'build', f'--target={TARGET}', '--release', f'--out-dir={scratch}/kova', 'cmd/kova'],
                       cwd=ROOT, env=dict(env, KOVA_INTERNAL_OBJECT=str(code)), check=True)
        linker = Linker(scratch)
        linker.link(code, out / 'kova.exe')
        install(out / 'kova.exe', kova, env)
        if with_tests:
            tests(kova, env, linker, out)
    return out / 'kova.exe'


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('dir', type=Path)
    parser.add_argument('--tests', action='store_true', help='also build the unit tests of src/host, for compiler_run.py')
    args = parser.parse_args()
    made = build(args.dir, args.tests)
    print(f'{made}, {made.stat().st_size / 1e6:.1f} MB')
