#!/usr/bin/env python3
"""Build or verify a Linux x86-64 written development runtime. See vendor/runtime/VENDOR.md."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile
import tomllib

ROOT = Path(__file__).resolve().parents[1]
TARGET = 'x86_64-linux-musl'
BUNDLE = Path(f'vendor/runtime/{TARGET}.tar.xz')
PIN = 'c18603917776159cd8c6235842b1c7f1d196f46a7eced41845dc78b5d5f0ae3b'
WRITER = Path('tools/runtime_index.kova')
# Don't let the host include paths needed to link the writer leak into target C.
C_ENV = dict(PATH=os.environ['PATH'], LC_ALL='C', SOURCE_DATE_EPOCH='0')


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def tree(root):
    # Fail on unreadable directories and links to untracked subtrees.
    files = {}
    for path in sorted(root.iterdir()):
        if path.is_file():
            files[path.name] = digest(path)
        elif path.is_dir() and not path.is_symlink():
            files.update({f'{path.name}/{name}': value for name, value in tree(path).items()})
        else:
            raise SystemExit(f'unsupported runtime input: {path}')
    return files


def identity(headers):
    if digest(BUNDLE) != PIN:
        raise SystemExit(f'wrong SHA-256: {BUNDLE}')
    # Cover the C include closure and the index writer's package, including new files.
    # Use logical names, never checkout paths or the executable built from these inputs.
    inputs = {name: tree(Path(name)) for name in (
        'lib/runtime', 'lib/std', 'vendor/mimalloc', 'compiler/src')}
    for path in (Path('tools/build_runtime.py'), WRITER, Path('compiler/kova.toml'), Path('compiler/c.h')):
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
    inputs['target'] = PIN
    inputs['clang-headers'] = tree(headers)
    for tool in ('clang', 'ar'):
        exe = shutil.which(tool)
        if not exe:
            raise SystemExit(f'{tool} not found on PATH')
        inputs[tool] = digest(Path(exe))
    return hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()


def build_c(runtime, obj, headers):
    target = runtime / TARGET
    cc = ['clang', '--no-default-config', f'--target={TARGET}', '-march=x86-64', '-nostdinc', '-isystem', headers]
    for name in (TARGET, 'generic-musl', 'x86-linux-any', 'any-linux-any'):
        cc.extend(['-isystem', runtime / 'include' / name])
    cc.extend(['-fno-pic', '-fno-pie', '-ffunction-sections', '-fdata-sections', '-ffile-prefix-map=lib/=', '-c'])
    common = ['-fvisibility=hidden', '-pthread', '-fstack-clash-protection', '-ffp-contract=off', '-fno-math-errno']

    def compile_one(source, output, flags):
        path = obj / output
        path.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([*cc, *flags, source, '-o', path], check=True, env=C_ENV)
        return path

    def archive(name, objects):
        subprocess.run(['ar', 'rcsD', target / f'libkova-{name}.a', *objects], check=True, env=C_ENV)

    archive('runtime-dev', [compile_one('lib/runtime/object.c', 'object.o', [
        *common, '-O0', '-fno-omit-frame-pointer', '-DKOVA_TRACE=1', '-DKOVA_INTERNAL_IO_AUTO=1',
        '-DKOVA_BUNDLED_HEAP=1', '-std=gnu11', '-Wno-psabi'])])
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


def build(out, kova, headers, stamp):
    if out.exists():
        raise SystemExit(f'expected a new output directory: {out}')
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as tmp:
        work = Path(tmp)
        # Compile a command in the compiler package without modifying the checkout.
        package = work / 'compiler'
        shutil.copytree('compiler/src', package / 'src')
        for name in ('kova.toml', 'c.h'):
            shutil.copyfile(Path('compiler') / name, package / name)
        command = package / 'cmd/runtime_index'
        command.mkdir(parents=True)
        shutil.copyfile(WRITER, command / 'main.kova')
        subprocess.run([kova, 'build', f'--out-dir={work}', 'compiler/cmd/runtime_index'],
                       cwd=work, check=True, stdout=sys.stderr)

        stage = work / 'install'
        runtime = stage / 'kova-runtime'
        with tarfile.open(BUNDLE) as bundle:
            bundle.extractall(runtime, filter='data')
        build_c(runtime, work / 'obj', headers)
        index = runtime / TARGET / 'runtime-dev.idx'
        subprocess.run([work / 'runtime_index', stage, stamp, index], check=True)
        with index.open('rb') as f:
            f.seek(8)
            if f.read(32).hex() != stamp:
                raise SystemExit('wrong runtime identity in generated index')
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
