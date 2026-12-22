#!/usr/bin/env python3
"""Train once, then build with the archived, digest-pinned compiler profile.

Use LLVM 22.1.8 Clang, llvm-objcopy, llvm-profdata and compiler-rt; put the
first three on PATH. Each invocation takes a fresh output directory. Use the
same checkout, native producer, runtime and C environment for both phases.
"""
import argparse
import hashlib
import json
from pathlib import Path
import shlex
import shutil
import subprocess
import sys

from qualify_compiler import ROOT, cold, inputs, seed, seed_build

sys.path.insert(0, str(ROOT / 'bench'))
from build_scale.gen import write_package  # noqa: E402


LLVM_VERSION = '22.1.8'


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def wrapper(path, script):
    path.write_text('#!/bin/sh\nset -eu\n' + script)
    path.chmod(0o755)
    return str(path)


def clang_wrapper(out, clang, *flags, objcopy=None, expected_ir=None):
    # Capture the exact object before the compiler's temporary directory goes away.
    script = '''previous=
for last; do
    if [ "$previous" = -c ]; then ir=$last; fi
    if [ "$previous" = -o ]; then object=$last; fi
    previous=$last
done
'''
    if expected_ir is not None:
        # Reject stale input before Clang can consume a profile or publish a binary.
        check = ('import hashlib, sys\n'
                 'with open(sys.argv[1], "rb") as f:\n'
                 '    if hashlib.file_digest(f, "sha256").hexdigest() != sys.argv[2]:\n'
                 '        sys.exit("training IR differs")')
        script += f'{shlex.join([sys.executable, "-c", check])} "$ir" {shlex.quote(expected_ir)}\n'
    script += f'{shlex.join([str(clang), *flags])} "$@"\n'
    if objcopy:
        # Instrument the very same IR, but return only the uninstrumented object
        # to Kova. Rename after codegen so the training and use profile keys match.
        script += f'{shlex.quote(str(clang))} -fprofile-generate "$@" -o instrumented.o\n'
        script += f'{shlex.quote(str(objcopy))} --redefine-syms=link-names instrumented.o\n'
    return wrapper(out / 'clang', f'{script}cp "$object" {shlex.quote(str(out / "core.o"))}\n')


def training_linker(path, driver, runtime):
    force = '___llvm_profile_runtime' if sys.platform == 'darwin' else '__llvm_profile_runtime'
    # Reuse the regular system-link command (startup, runtime, C and archives),
    # substituting Clang's original instrumented object for Kova's code object.
    return wrapper(path, f'''training=no
for arg; do
    shift
    case "$arg" in
        */kova-code.o) arg="$PWD/instrumented.o"; training=yes;;
    esac
    set -- "$@" "$arg"
done
if [ "$training" = yes ]; then
    set -- "$@" -Wl,-u,{force} {shlex.quote(str(runtime))}
fi
exec {shlex.join(driver)} "$@"
''')


def llvm_tool(name):
    tool = shutil.which(name)
    seed.require(tool, f'missing {name} {LLVM_VERSION}')
    version = subprocess.check_output([tool, '--version'], text=True)
    prefix = 'clang' if name == 'clang' else 'LLVM'
    seed.require(any(line.split()[:3] == [prefix, 'version', LLVM_VERSION] for line in version.splitlines()),
                 f'expected {name} {LLVM_VERSION}, got {version.strip()}')
    return str(Path(tool).absolute())


def build(native, work, *, runtime=None, profile=None, expected_ir=None):
    env = cold(work)
    flags = []
    objcopy = None
    if runtime:
        objcopy = llvm_tool('llvm-objcopy')
        driver = shlex.split(env.get('CC', 'cc'))
        env.update(CC=training_linker(work / 'train-cc', driver, runtime),
                   KOVA_INTERNAL_LLVM_LINK_MAP='link-names')
    else:
        flags = [f'-fprofile-use={profile}', '-Werror=profile-instr-out-of-date',
                 '-Werror=profile-instr-unprofiled']
    # Resolve before writing the wrapper, which is itself called clang.
    clang = llvm_tool('clang')
    env.update(KOVA_INTERNAL_LLVM_IR='core.ll',
               KOVA_INTERNAL_LLVM_CLANG=clang_wrapper(work, clang, *flags, objcopy=objcopy,
                                                     expected_ir=expected_ir))
    subprocess.run([native, '--internal-llvm', '--release', '--out-dir=bin', ROOT / 'compiler/cmd/kova'],
                   cwd=work, env=env, check=True)
    return work / 'bin/kova'


def train(instrumented, work):
    source = inputs(work)
    write_package(work / 'scale', 100_000, 964)
    raw = []
    for name, args in [('dev', ['build', '--out-dir=dev', 'compiler/cmd/kova']),
                       ('check', ['check', 'compiler']),
                       ('scale', ['build', '--out-dir=product', 'scale'])]:
        path = work / f'{name}.profraw'
        subprocess.run([instrumented, *args], cwd=work, check=True,
                       env=dict(cold(work / f'env-{name}'), LLVM_PROFILE_FILE=str(path)))
        seed.require(path.stat().st_size, f'empty {path}')
        raw.append(path)
    profile = work / 'compiler.profdata'
    subprocess.run([llvm_tool('llvm-profdata'), 'merge', '--failure-mode=any', *raw, '-o', profile], check=True)
    manifest = work / 'profile.json'
    manifest.write_text(json.dumps(dict(source=source, ir=digest(work / 'core.ll'),
                                        profile=digest(profile)), sort_keys=True) + '\n')
    print(f'{manifest} sha256={digest(manifest)}')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('native', type=Path)
    parser.add_argument('work', type=Path)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--train', type=Path, metavar='PROFILE_RUNTIME')
    mode.add_argument('--use', nargs=2, metavar=('MANIFEST', 'SHA256'))
    args = parser.parse_args()
    work = args.work.absolute()
    work.mkdir()
    native = args.native.absolute()
    if args.train:
        binary = build(native, work, runtime=args.train.resolve(strict=True))
        assets = native.with_name('kova-runtime')
        if assets.is_dir():
            binary.with_name('kova-runtime').symlink_to(assets)
        train(binary, work)
    else:
        path, expected = args.use
        manifest = Path(path).absolute()
        seed.require(digest(manifest) == expected, 'wrong profile manifest')
        recorded = json.loads(manifest.read_text())
        seed.require(isinstance(recorded, dict) and all(isinstance(recorded.get(key), str)
                     for key in ('source', 'ir', 'profile')), 'invalid profile manifest')
        profile = manifest.with_name('compiler.profdata')
        seed.require(digest(profile) == recorded['profile'], 'wrong profile')
        seed.require(seed_build.sources(ROOT / 'compiler') == recorded['source'], 'training source differs')
        binary = build(native, work, profile=profile, expected_ir=recorded['ir'])
        print(f'{binary} sha256={digest(binary)}')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f'compiler profile: {error}')
