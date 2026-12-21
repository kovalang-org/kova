#!/usr/bin/env python3
"""Build Linux native assets or a standalone x86-64 written development runtime. See vendor/runtime/VENDOR.md."""

import argparse
import hashlib
import json
import os
import platform
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import tomllib

from bootstrap import seed

ROOT = Path(__file__).resolve().parents[1]
TARGET = 'x86_64-linux-musl'
ARM = 'aarch64-linux-musl'
PINS = {
    TARGET: 'c18603917776159cd8c6235842b1c7f1d196f46a7eced41845dc78b5d5f0ae3b',
    ARM: 'b113c7de33cd1c28e92ffe2478779b8d7801d8da303c38f418db0837db2651d7',
}
WRITER = Path('tools/runtime_index.kova')
MODES = {'dev': ['-O0', '-fno-omit-frame-pointer'], 'release': ['-O2', '-fno-optimize-sibling-calls']}
BACKENDS = {'': ['-DKOVA_INTERNAL_IO_AUTO=1'], '-threads': []}
# Don't let the host include paths needed to link the writer leak into target C.
C_ENV = dict(PATH=os.environ['PATH'], LC_ALL='C', SOURCE_DATE_EPOCH='0')


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def files(root, *, skip_outputs=False):
    # Fail on unreadable directories and links to untracked subtrees.
    for path in sorted(root.iterdir()):
        if skip_outputs and path.name == 'kova-out' and path.is_dir():
            continue
        if path.is_file():
            yield path
        elif path.is_dir() and not path.is_symlink():
            yield from files(path, skip_outputs=skip_outputs)
        else:
            raise SystemExit(f'unsupported runtime input: {path}')


def tree(root):
    return {str(path.relative_to(root)): digest(path) for path in files(root)}


def bundle(triple):
    return Path(f'vendor/runtime/{triple}.tar.xz')


def writer_inputs():
    # Hash and stage the same package closure. Like the isolated compiler build,
    # require local dependencies inside compiler/ and leave build outputs behind.
    root = Path('compiler')
    yield root / 'kova.toml'
    yield root / 'c.h'
    yield from files(root / 'src', skip_outputs=True)
    pending = [root]
    seen = {root}
    while pending:
        package = pending.pop()
        manifest = tomllib.loads((package / 'kova.toml').read_text())
        for dep in manifest.get('deps', {}).values():
            if 'git' in dep:  # The staged manifest pins the cache entry by content.
                continue
            path = Path(os.path.normpath(package / dep['path']))
            if not path.is_relative_to(root):
                raise ValueError(f'compiler dependency outside {root}: {path}')
            if path.resolve() != path.absolute():
                raise ValueError(f'linked compiler dependency: {path}')
            if path not in seen:
                pending.append(path)
                seen.add(path)
                yield from files(path, skip_outputs=True)


def identity(headers):
    if digest(bundle(TARGET)) != PINS[TARGET]:
        raise SystemExit(f'wrong SHA-256: {bundle(TARGET)}')
    # Cover the C include closure and the index writer's package, including new files.
    # Use logical names, never checkout paths or the executable built from these inputs.
    inputs = {name: tree(Path(name)) for name in ('lib/runtime', 'lib/std', 'vendor/mimalloc')}
    for path in (Path('tools/build_runtime.py'), WRITER, *writer_inputs()):
        inputs[str(path)] = digest(path)
    # The writer links the bootstrap kit. Preserve search order but not its location.
    for name in ('CPATH', 'LIBRARY_PATH'):
        paths = os.environ.get(name, '').split(os.pathsep)
        if not all(Path(p).is_absolute() for p in paths):
            raise SystemExit(f'set {name} to absolute bootstrap kit directories')
        inputs[name] = [tree(Path(p)) for p in paths]
    # The writer must use the std sources paired with the bootstrap std image.
    std = Path(os.environ.get('KOVA_SELFHOST_STD_SOURCE', ''))
    if not std.is_absolute():
        raise SystemExit('set KOVA_SELFHOST_STD_SOURCE to the absolute bootstrap std directory')
    inputs['writer-std'] = tree(std)
    inputs['target'] = PINS[TARGET]
    inputs['clang-headers'] = tree(headers)
    for tool in ('clang', 'ar'):
        exe = shutil.which(tool)
        if not exe:
            raise SystemExit(f'{tool} not found on PATH')
        inputs[tool] = digest(Path(exe))
    return hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()


def variants(full):
    for mode, optimization in MODES.items():
        trace = ['-DKOVA_TRACE=1'] if mode == 'dev' else []
        for suffix, backend in BACKENDS.items():
            yield f'runtime-{mode}{suffix}', optimization + trace + backend
            if not full:  # The standalone kit needs only development with automatic I/O.
                return


def build_c(runtime, obj, headers, *, host_linker=None, cross=False):
    full = cross or host_linker is not None
    for triple in PINS if full else (TARGET,):
        if digest(bundle(triple)) != PINS[triple]:
            raise ValueError(f'wrong runtime bundle digest: {triple}')
        with tarfile.open(bundle(triple)) as archive:
            archive.extractall(runtime, filter='data')
        build_musl(runtime, obj, headers, triple, host_linker, full)


def host_arch():
    arch = platform.machine()
    if sys.platform != 'linux' or f'{arch}-linux-musl' not in PINS:
        raise ValueError(f'unsupported native runtime host: {sys.platform} {arch}')
    return arch


def baseline(arch):
    # Baseline ARMv8 atomics, with no calls to an external libgcc dispatcher.
    return {'aarch64': ['-march=armv8-a', '-mno-outline-atomics'], 'x86_64': ['-march=x86-64']}[arch]


def musl_cc(runtime, headers, triple):
    arch = triple.split('-')[0]
    cc = ['clang', '--no-default-config', f'--target={triple}', '-nostdinc', '-isystem', headers, *baseline(arch)]
    linux = 'aarch64-linux-any' if triple == ARM else 'x86-linux-any'
    for name in (triple, 'generic-musl', linux, 'any-linux-any'):
        cc.extend(['-isystem', runtime / 'include' / name])
    cc.extend(['-fno-pic', '-fno-pie', '-ffunction-sections', '-fdata-sections', '-ffile-prefix-map=lib/='])
    return cc


def build_musl(runtime, obj, headers, triple, host_linker, full):
    target = runtime / triple
    cc = [*musl_cc(runtime, headers, triple), '-c']
    common = ['-fvisibility=hidden', '-pthread', '-fstack-clash-protection', '-ffp-contract=off', '-fno-math-errno']

    def compile_one(source, output, flags):
        path = obj / output
        path.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([*cc, *flags, source, '-o', path], check=True, env=C_ENV)
        return path

    def archive(name, objects):
        subprocess.run(['ar', 'rcsD', target / f'libkova-{name}.a', *objects], check=True, env=C_ENV)

    base = [*common, '-std=gnu11', '-Wno-psabi']
    for name, variant in variants(full):
        archive(name, [compile_one('lib/runtime/object.c', 'object.o', [*base, *variant, '-DKOVA_BUNDLED_HEAP=1'])])
    archive('heap', [compile_one('vendor/mimalloc/src/static.c', 'kova-heap.o', [
        '-O2', '-Ivendor/mimalloc/include', '-DMI_KOVA_LAZY_INIT=1', '-ftls-model=local-exec',
        '-DMI_MALLOC_OVERRIDE', '-DNDEBUG'])])
    shutil.copyfile('vendor/mimalloc/LICENSE', target / 'mimalloc-LICENSE')

    std = Path('lib/std')
    sources = [Path(s) for s in tomllib.loads((std / 'kova.toml').read_text())['c']['sources']]
    dirs = dict.fromkeys(f'-I{std / d}' for s in sources for d in (s.parent, s.parts[0]))
    # Preserve manifest order and distinct objects with the same basename.
    flags = [*common, '-O2', '-fno-optimize-sibling-calls', *dirs, '-include']
    archive('std', [
        compile_one(std / s, s.with_suffix('.o'), [*flags, std / s.parts[0] / f'{s.parts[0]}_names.h'])
        for s in sources
    ])

    if host_linker and triple == f'{host_arch()}-linux-musl':
        build_host(runtime, obj, base, std, sources, flags, host_linker)


def build_host(runtime, obj, base, std, sources, flags, host_linker):
    # The system link and the in-memory loader need the same PIC runtime.
    # Its allocator is private, never a replacement for the host's malloc.
    arch = host_arch()
    gnu = runtime / f'{arch}-linux-gnu'
    gnu.mkdir()
    (runtime / 'std').mkdir()

    def clang(*args):
        subprocess.run(['clang', '--no-default-config', *baseline(arch), '-fPIC', '-ffile-prefix-map=lib/=',
                        '-ffunction-sections', '-fdata-sections', *args], env=C_ENV, check=True)

    heap = obj / 'private.o'
    clang('-O2', '-fvisibility=hidden', '-Ivendor/mimalloc/include', '-include', 'vendor/mimalloc/kova_names.h',
          '-DNDEBUG', '-DMI_KOVA_LOCAL_THP=1', '-c', 'vendor/mimalloc/src/static.c', '-o', heap)
    def shared(name, *inputs):
        clang('-shared', f'--ld-path={host_linker}', *inputs, '-pthread', '-Wl,--no-as-needed', '-lm',
              '-o', runtime / f'lib{name}.so')

    def private(name, *options):
        combined = gnu / f'{name}.o'
        clang(*base, *options, '-DKOVA_LINK_PRIVATE_HEAP=1', '-c', 'lib/runtime/object.c', '-o', obj / 'host.o')
        subprocess.run([host_linker, '-r', obj / 'host.o', heap, '-o', combined], env=C_ENV, check=True)
        return combined

    # Libraries always use threads and never trace frames, even in development.
    for mode, optimization in MODES.items():
        private(f'kova-runtime-{mode}-threads-library', *optimization, '-DKOVA_LIBRARY=1')
    for runtime_name, variant in variants(True):
        name = f'kova-{runtime_name}'
        combined = private(name, *variant)
        shared(name, combined)
        # The checked shared runtime switches heaps at start-up. The checked
        # system link uses checking from the first allocation. Neither links mimalloc.
        shared(name + '-checked', *base, *variant, 'lib/runtime/object.c')
        clang(*base, *variant, '-DKOVA_LINK_CHECKED_HEAP=1', '-c', 'lib/runtime/object.c',
              '-o', gnu / f'{name}-checked.o')

    for module in dict.fromkeys(s.parts[0] for s in sources):
        exports = obj / f'{module}.map'
        exports.write_text(f'{{ global: kova_{module}_*; local: *; }};\n')
        clang('-shared', f'--ld-path={host_linker}', *flags, std / module / f'{module}_names.h',
              *(std / s for s in sources if s.parts[0] == module),
              f'-Wl,--version-script={exports}', '-o', runtime / 'std' / f'{module}.so')


def build_index_writer(work, kova, env):
    # Compile a command in the compiler package without modifying the checkout.
    for path in writer_inputs():
        dest = work / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, dest)
    command = work / 'compiler/cmd/runtime_index'
    command.mkdir(parents=True)
    shutil.copyfile(WRITER, command / 'main.kova')
    seed.compiler_deps(work, env, stage=False)
    subprocess.run([kova, 'build', f'--out-dir={work}', 'compiler/cmd/runtime_index'],
                   cwd=work, env=env, check=True, stdout=sys.stderr)


def write_index(work, kova, stage, stamp, *, full=False):
    build_index_writer(work, kova, os.environ.copy())
    subprocess.run([work / 'runtime_index', stage, stamp, 'full' if full else 'dev'], check=True)
    verify_indexes(stage, stamp, full)


def verify_indexes(stage, stamp, full):
    for triple in PINS if full else (TARGET,):
        for name, _ in variants(full):
            verify_index(stage / 'kova-runtime' / triple / f'{name}.idx', stamp)


def verify_index(index, stamp):
    with index.open('rb') as f:
        if f.read(8) != b'KOVARIX\x03' or f.read(32).hex() != stamp:
            raise SystemExit(f'wrong runtime identity in {index}')


def build(out, kova, headers, stamp):
    if out.exists():
        raise SystemExit(f'expected a new output directory: {out}')
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as tmp:
        work = Path(tmp)
        stage = work / 'install'
        runtime = stage / 'kova-runtime'
        build_c(runtime, work / 'obj', headers)
        write_index(work, kova, stage, stamp)
        if identity(headers) != stamp:
            raise SystemExit('runtime inputs changed during build')
        receipt = {'identity': stamp, 'files': tree(runtime)}
        (stage / 'runtime.json').write_text(json.dumps(receipt, indent=2) + '\n')
        stage.rename(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path, help='bin directory to create or verify')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--kova', type=Path, help='bootstrap compiler with its build environment set')
    mode.add_argument('--verify', action='store_true', help='check against current sources and toolchain')
    args = parser.parse_args()
    out = args.out.resolve()
    kova = args.kova.resolve() if args.kova else None
    os.chdir(ROOT)
    resource = subprocess.check_output(['clang', '--no-default-config', '-print-resource-dir'], env=C_ENV, text=True)
    headers = Path(resource.strip()) / 'include'
    stamp = identity(headers)
    if args.verify:
        receipt = json.loads((out / 'runtime.json').read_text())
        if receipt != {'identity': stamp, 'files': tree(out / 'kova-runtime')}:
            raise SystemExit('stale or mixed runtime: rebuild in a fresh directory')
    else:
        build(out, kova, headers, stamp)
    print(stamp)


if __name__ == '__main__':
    main()
