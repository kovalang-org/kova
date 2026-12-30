#!/usr/bin/env python3
"""Build `kova.exe`, the compiler for x86-64 or arm64 Windows, on Windows, Linux or a Mac.

  python tools/windows_compiler.py DIR [--target=windows-arm64]    # new folder: kova.exe, kova-runtime and kova.map

The default target is the native processor on Windows and windows-x86_64 elsewhere.
Set KOVA to the compiler executable. On Linux or macOS, leave it unset to build this checkout's compiler from the seed.
Kova writes the object. The pinned llvm-mingw supplies the headers Kova reads, the compiler of the runtime and the
compiler's own C, and LLD to link them with the pinned C reader, the heap and `std`'s C. No Windows SDK is needed.

DIR can be moved whole. Its `kova-runtime` has `std`, its declarations and code, the guides, and the runtime for Windows. It
has what programs for Linux, macOS, Android and browsers link as far as the install of `$KOVA` has.
"""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import tomllib

import build_android
import build_windows
import cread
import llvm_mingw
import windows_target
from build_runtime import digest

sys.path.insert(0, str(build_windows.ROOT / 'tools/gate'))
import std_objects  # noqa: E402

ROOT = build_windows.ROOT
EXE = '.exe' if os.name == 'nt' else ''
# The import libraries of llvm-mingw for what the compiler's own C and the reader call beside a program of Kova's.
MORE = ('ucrtbase', 'kernel32', 'ntdll')
# Its calls to the system, and of `src/hosted/`, which loads code inside the compiler, what needs none loaded: Windows does
# without.
TESTED = ['src/host', 'src/hosted/launch.test.kova', 'src/hosted/crash_note.test.kova']
# Subjects that Windows lacks leave some of `core/` without a caller.
C_FLAGS = ['-O2', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function', '-Wno-unknown-warning-option',
           '-Wno-unterminated-string-initialization']


# What a program for another system links, from an install that has it.
KITS = ('x86_64-linux-musl', 'aarch64-linux-musl', 'aarch64-macos', 'browser-wasm', 'include', *windows_target.RUNTIMES,
        *build_android.TARGETS)

PACKS = ('std-prefix.image', 'std-written.pack', 'std-hosted.pack', 'std-release.pack')
INDEX = b'KOVARIX\x03'  # how an index of a runtime's archives begins (src/link/runtime_index.kova)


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


def files(tree):
    """Relative names, case sensitive even on Windows. Never follow links or skip unreadable directories."""
    if tree.is_symlink() or (os.name == 'nt' and tree.is_junction()):
        raise ValueError(f'unexpected link: {tree}')
    for path in tree.iterdir():
        if path.is_symlink():
            raise ValueError(f'unexpected link: {path}')
        if path.is_dir():
            for name in files(path):
                yield f'{path.name}/{name}'
        elif path.is_file():
            yield path.name
        else:
            raise ValueError(f'invalid file: {path}')


def sources(root):
    # std_digest consumes byte-sorted UTF-8 names, not the host's path order or file modes.
    return {part: {name.encode(): (root / part / name).read_bytes() for name in sorted(files(root / part))}
            for part in ('lib/std', 'lib/runtime', 'docs')}


def manifest(assets):
    # Called before adding the snapshot, std images or commit. Sort by component like Unix Path.
    return {name: digest(assets / name) for name in sorted(files(assets), key=lambda name: name.split('/'))}


def listing(hashes):
    return ''.join(f'{value} {name}\n' for name, value in hashes.items()).encode()


def snapshot(assets, inputs, driver, runtime, archives):
    """The distribution format of std_assets/snapshot.kova, without Unix inode pins or the Unix build store."""
    dest = assets / 'snapshot'
    pins = []
    for part, group in inputs.items():
        for name, data in group.items():
            relative = f'{part}/{name.decode()}'
            path = dest / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open('xb') as stream:
                stream.write(data)
            pins.append(f'sha256:{hashlib.sha256(data).hexdigest()} {relative}')
    record = runtime + std_objects.std_digest(runtime, inputs['lib/std'])
    (assets / 'std.inputs').write_bytes(record)
    hashes = b''.join(bytes.fromhex(digest(assets / name)) for name in PACKS)
    guides = [name for name in inputs['docs'] if name.endswith(b'.md') and b'/' not in name]
    inventory = b'KOVASTD2' + record + hashes + b'\n'.join(inputs['lib/std']) + b'\n\n' + b'\n'.join(guides)
    (dest / 'inventory').write_bytes(inventory)
    (dest / 'manifest').write_bytes(listing(archives))
    (dest / 'driver').write_bytes(driver + runtime)
    (dest / 'sources').write_bytes('\n'.join(pins).encode())
    binaries, headers = [], []
    for name, value in archives.items():
        (headers if name.startswith('include/') else binaries).append(f'sha256:{value} {name}')
    (dest / 'runtime').write_bytes('\n'.join(binaries).encode())
    (dest / 'headers').write_bytes('\n'.join(headers).encode())
    sealed = [dest / name for name in ('inventory', 'runtime', 'sources', 'headers')]
    sealed.extend(assets / name for name in ('std.inputs', *PACKS, 'snapshot/manifest', 'snapshot/driver', 'commit'))
    (dest / 'seal').write_bytes(','.join('sha256:' + digest(path) for path in sealed).encode())


def install(kova, built, writer, env, target):
    """`kova-runtime` beside `kova`, sealed as a release's is, so that it can be moved. `built`: the archives for Windows."""
    assets = kova.with_name('kova-runtime')
    assets.mkdir()
    reader = cread.verified(ROOT, target.name) / 'libkova_cread.a'
    shutil.copyfile(reader, assets / reader.name)
    inputs = sources(ROOT)
    build_windows.install(built, kova, target)
    for kit in KITS:
        if kit == target.runtime:  # rebuilt above with this compiler
            continue
        found = writer.with_name('kova-runtime') / kit
        if found.is_dir():
            for relative in files(found):
                path = assets / kit / relative
                path.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(found / relative, path)
    driver = identify(kova)
    # An inherited kit embeds its previous install's ID. Hash the same bytes on every rebuild.
    indexes = list(assets.glob('*/*.idx'))
    for index in indexes:
        with index.open('r+b') as file:
            if file.read(len(INDEX)) != INDEX or len(file.read(32)) != 32:
                raise SystemExit(f'windows_compiler: {index} has another format')
            file.seek(len(INDEX))
            file.write(bytes(32))
    name = hashlib.sha256(b'Kova runtime v1' + listing(manifest(assets))).digest()
    for index in indexes:
        with index.open('r+b') as file:
            file.seek(len(INDEX))
            file.write(name)
    archives = manifest(assets)
    env = dict(env, KOVA_SELFHOST_RUNTIME_ID=name.hex(), KOVA_SELFHOST_STD_SOURCE=str(ROOT / 'lib/std'))
    subprocess.run([writer, '--internal-std-prefix-image', assets / 'std-prefix.image', target.name], cwd=ROOT, env=env, check=True)
    # No program is loaded in memory there.
    (assets / 'std-hosted.pack').write_bytes(b'none for Windows\n')
    making = [subprocess.Popen([writer, '--internal-std-pack', form, assets / f'std-{form}.pack', target.name], cwd=ROOT, env=env)
              for form in ('written', 'release')]
    if any([pack.wait() for pack in making]):
        raise SystemExit('windows_compiler: a pack of std failed')
    (assets / 'commit').write_bytes(subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT))
    snapshot(assets, inputs, driver, name, archives)


class Linker:
    """Links an object of `kova`'s with the compiler's own C, the reader, the runtime, the heap and `std`'s C."""

    def __init__(self, scratch, target):
        self.target = target
        self.scratch = scratch
        headers = build_windows.unpack(scratch)
        self.built = built = scratch / 'built'
        built.mkdir()
        tools = llvm_mingw.programs()
        compiler = tools / f'clang-23{EXE}'
        # The Windows distribution names LLD only ld.lld.exe.
        self.lld = [tools / f'ld.lld{EXE}', '-flavor', 'link']
        build_windows.build(built, headers, (target.triple,), clang=compiler, lld=self.lld)
        clang = build_windows.cc(headers, target.triple, compiler)
        self.parts = []
        for source in (*tomllib.loads((ROOT / 'kova.toml').read_text(encoding='utf-8'))['c']['sources'], build_windows.TLS):
            self.parts.append(scratch / f'{Path(source).stem}.o')
            build_windows.run([*clang, *C_FLAGS, '-c', source, '-o', self.parts[-1]], cwd=ROOT)
        self.parts += [
            cread.verified(ROOT, target.name) / 'libkova_cread.a',
            *(built / target.triple / f'libkova-{name}.a' for name in ('runtime-release', 'std', 'heap', 'support')),
            *build_windows.import_libraries(built, scratch, {}, target, lld=self.lld),
            *(tools.parent / f'{target.mingw}/lib/lib{name}.a' for name in MORE)]

    def link(self, code, out):
        # As Kova's linker does: 8 MiB for the first thread's stack, and no two functions made one. Sections on pages in the
        # file too, where the place for the compiler's ID is looked for.
        build_windows.lld_link('/nologo', '/timestamp:0', '/nodefaultlib', '/subsystem:console', '/entry:kova_entry', '/stack:0x800000',
                               '/opt:ref,noicf', '/filealign:4096', f'/out:{out}', f'/map:{out.with_suffix(".map")}', code, *self.parts,
                               cwd=self.scratch, lld=self.lld)


def tests(kova, env, linker, out):
    """The unit tests of the compiler's calls to the system: a program for each of TESTED, and its tests in its order, each with
    the panic it wants."""
    names = {}
    for tested in TESTED:
        code = linker.scratch / 'tests.obj'
        words = [kova, 'test', f'--target={linker.target.name}', '--release', tested]
        unlinked = dict(env, KOVA_INTERNAL_OBJECT=str(code), KOVA_INTERNAL_RUNNER='none')
        subprocess.run(words, cwd=ROOT, env=unlinked, check=True)
        listed = subprocess.run([*words, '--list'], cwd=ROOT, env=unlinked, check=True, stdout=subprocess.PIPE, text=True).stdout
        program = f'{tested.replace("/", "-").removesuffix(".test.kova")}-tests.exe'
        linker.link(code, out / program)
        panics = {}
        for file in [ROOT / tested] if tested.endswith('.kova') else (ROOT / tested).glob('*.test.kova'):
            panics |= re.findall(r'^test "(.*?)"(?:\s*\([^)]*\))? panics "(.*?)"', file.read_text(encoding='utf-8'), re.M)
        names[program] = [(name, panics.get(name)) for name in (line.split(': ', 1)[1] for line in listed.splitlines())]
    (out / 'tests.json').write_text(json.dumps(names, indent=1))


@contextmanager
def publishing(destination, scratch):
    # A sibling inherits the destination parent's permissions. On Windows a TemporaryDirectory
    # has a private ACL that would also apply to the finished install after a rename.
    stage = scratch.with_suffix('.install')
    stage.mkdir()
    try:
        yield stage
        stage.rename(destination)
    except BaseException:
        shutil.rmtree(stage)
        raise


def build(out, kova, with_tests=False, *, target=build_windows.DEFAULT):
    start = time.monotonic()
    destination = out.absolute()
    if destination.exists():
        raise FileExistsError(f'use a new output folder: {destination}')
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination.parent) as scratch:
        scratch = Path(scratch)
        if kova:
            env = dict(os.environ, KOVA_SELFHOST_STD_SOURCE=str(ROOT / 'lib/std'),
                       KOVA_SELFHOST_RUNTIME_BIN=str(scratch), KOVA_SELFHOST_RUNTIME_ID='0' * 64)
        else:
            import windows_lane
            kova, env = windows_lane.compiler(scratch)
        env.pop('KOVA_SELFHOST_STD_PREFIX', None)
        env.pop('KOVA_SELFHOST_STD_SNAPSHOT', None)
        code = scratch / 'kova.obj'
        env['CC'] = str(llvm_mingw.programs() / f'{target.mingw}-clang{EXE}')
        subprocess.run([kova, 'build', '--no-cache', f'--target={target.name}', '--release', f'--out-dir={scratch}/kova', 'cmd/kova'],
                       cwd=ROOT, env=dict(env, KOVA_INTERNAL_OBJECT=str(code)), check=True)
        linker = Linker(scratch, target)
        with publishing(destination, scratch) as stage:
            linker.link(code, stage / 'kova.exe')
            install(stage / 'kova.exe', linker.built, kova, env, target)
            if with_tests:
                tests(kova, env, linker, stage)
    binary = destination / 'kova.exe'
    print(f'{binary}: {time.monotonic() - start:.1f} s, {binary.stat().st_size / 1e6:.1f} MB, {digest(binary)}', flush=True)
    return binary


def products(binary):
    runtime = binary.with_name('kova-runtime')
    result = {}
    for name in files(runtime):
        path = runtime / name
        if not path.stat().st_size and name != 'snapshot/headers' and not name.startswith('include/'):
            raise ValueError(f'unexpected size: {path}')
        result[name] = digest(path)
    for required in (*PACKS, 'std.inputs', 'commit', 'snapshot/headers', 'snapshot/seal', 'snapshot/manifest',
                     'snapshot/inventory', 'snapshot/runtime', 'snapshot/sources', 'snapshot/driver'):
        if required not in result:
            raise ValueError(f'missing {runtime / required}')
    if binary.is_symlink() or not binary.is_file() or not binary.stat().st_size:
        raise ValueError(f'invalid compiler: {binary}')
    return {'kova.exe': digest(binary)} | {f'kova-runtime/{name}': value for name, value in result.items()}


def bootstrap(out, cross, target):
    target.check_compiler(cross)
    expected = products(cross)
    driver = cross
    for generation in ('A', 'B', 'C'):
        driver = build(out / generation, driver, target=target)
        got = products(driver)
        different = [name for name in expected.keys() | got.keys() if expected.get(name) != got.get(name)]
        if different:
            raise ValueError(f'{driver} differs from {cross}: {sorted(different)}')
    print(f'Compiler and all {len(expected) - 1} runtime files match the cross-build.')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('dir', type=Path)
    parser.add_argument('--target', choices=windows_target.TARGETS)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--tests', action='store_true', help='also build unit tests of the compiler, for compiler_run.py')
    mode.add_argument('--bootstrap', action='store_true', help='rebuild three times and compare with the cross-build')
    args = parser.parse_args()
    try:
        driver = Path(os.environ['KOVA']).resolve(strict=True) if os.environ.get('KOVA') else None
        if (os.name == 'nt' or args.bootstrap) and not driver:
            parser.error('set KOVA to the path of the cross-built kova.exe')
        host = windows_target.native() if os.name == 'nt' else None
        target = windows_target.TARGETS[args.target] if args.target else host or windows_target.DEFAULT
        if args.bootstrap and host and target != host:
            parser.error(f'cannot bootstrap {target.name} on {host.name}')
        if args.bootstrap:
            bootstrap(args.dir, driver, target)
        else:
            build(args.dir, driver, args.tests, target=target)
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'windows_compiler: {error}')
