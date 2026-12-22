#!/usr/bin/env python3
"""Build and check the ship fixture twice per lane, with an isolated runner for the executables."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess as sp
import sys

from core_llvm import ROOT, build_command
import cread
from no_core_dumps import no_core_dumps


FIXTURE = ROOT / 'compiler/pilots/ship_route'


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def logged(name, argv, cwd, env):
    result = sp.run(argv, cwd=cwd, env=env, capture_output=True, timeout=120)
    for stream in ('stdout', 'stderr'):
        (cwd / f'{name}.{stream}').write_bytes(getattr(result, stream))
    print(f'{cwd.name}/{name}: exit {result.returncode}', flush=True)
    if result.stderr:
        print(result.stderr.decode(errors='replace'), end='', flush=True)
    return result


def wrapper(path, script):
    path.write_text('#!/bin/sh\nset -eu\n' + script)
    path.chmod(0o755)
    return str(path)


def clang_wrapper(out, clang, *flags, probe=None, objcopy=None, expected_ir=None):
    obj = shlex.quote(str(out / 'core.o'))
    extra = ''
    if probe == 'cap':
        # Exactly one byte beyond the read limit, without generating a huge program.
        extra = 'dd if=/dev/zero of="$last" bs=1 count=1 seek=67108864 2>/dev/null\n'
    elif probe == 'import':
        extra = '''cp "$ir" probe.ll
cat >> probe.ll <<'EOF'
@probe.slot = internal global i32 0
@llvm.used = appending global [1 x ptr] [ptr @probe_call], section "llvm.metadata"
declare i32 @getpid()
define internal void @probe_call() {
  %pid = call i32 @getpid()
  store volatile i32 %pid, ptr @probe.slot
  ret void
}
EOF
# The oracle puts the input immediately after -c, and -o follows it.
while [ "$1" != -c ]; do set -- "$@" "$1"; shift; done
shift 2
set -- "$@" -c probe.ll
'''
    # Capture the exact object before the compiler's temporary directory goes away.
    locate = '''previous=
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
        locate += f'{shlex.join([sys.executable, "-c", check])} "$ir" {shlex.quote(expected_ir)}\n'
    compile_ir = f'{shlex.join([str(clang), *flags])} "$@"\n'
    if probe == 'import':
        compile_ir = extra + compile_ir
    elif probe == 'cap':
        compile_ir += extra.replace('$last', '$object')
    if objcopy:
        # Instrument the very same IR, but return only the uninstrumented object
        # to Kova. Rename after codegen so the training and use profile keys match.
        compile_ir += f'{shlex.quote(str(clang))} -fprofile-generate "$@" -o instrumented.o\n'
        compile_ir += f'{shlex.quote(str(objcopy))} --redefine-syms=link-names instrumented.o\n'
    return wrapper(out / 'clang', locate + compile_ir + f'cp "$object" {obj}\n')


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


def runtime_run(directory, fixture, binary, runner, *, fault=False, train=False):
    directory.mkdir()
    shutil.copy2(binary, directory / 'ship_route')
    shutil.copytree(fixture / 'input', directory / 'input')
    # The supplied runner hides host tools at execution time. Do not pass
    # build settings or tool paths into the fixture's environment.
    env = {k: os.environ[k] for k in ('PATH', 'HOME', 'XDG_RUNTIME_DIR') if k in os.environ}
    env['LC_ALL'] = 'C'
    if train:
        env['LLVM_PROFILE_FILE'] = 'parent.profraw'
    argv = [*runner, './ship_route', *(['fault'] if fault else ['input/c.h', 'store'])]
    result = logged('run', argv, directory, env)
    if fault:
        return result
    if result.returncode or result.stderr or not re.fullmatch(
        rb'header pilot_decl: [0-9]+ bytes; slots 98, 106; child ok\n', result.stdout
    ):
        raise ValueError(f'{directory}: fixture did not complete: {result.stdout!r}')
    if train and not all((directory / file).stat().st_size for file in ('parent.profraw', 'child.profraw')):
        raise ValueError(f'{directory}: empty raw profile')
    print(result.stdout.decode(), end='')
    return result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path, help='fresh output directory')
    parser.add_argument('--install', type=Path, required=True, help='install of kova, as tools/kova_at.py prints')
    parser.add_argument('--clang', type=Path, required=True)
    parser.add_argument('--profdata', type=Path, required=True)
    parser.add_argument('--profile-runtime', type=Path, required=True)
    parser.add_argument('--cc', required=True, help='absolute path to the system link driver')
    parser.add_argument('--runner', required=True, help='shell words for the compiler-free run command prefix')
    args = parser.parse_args()
    no_core_dumps()
    out, install = args.out.resolve(), args.install.resolve()
    kova = install / 'bin/kova'
    clang = args.clang.absolute()
    profdata = args.profdata.absolute()
    objcopy = profdata.with_name('llvm-objcopy')
    runtime = args.profile_runtime.resolve(strict=True)
    cc = Path(args.cc).absolute()
    runner = shlex.split(args.runner)
    executable = shutil.which(runner[0]) if runner else None
    if executable is None:
        parser.error('--runner must start with an executable command')
    runner[0] = str(Path(executable).absolute())
    out.mkdir()
    target = 'macos-arm64' if sys.platform == 'darwin' else 'linux-' + platform.machine().replace('aarch64', 'arm64')
    stash = ROOT / 'vendor/kstash' / target
    fixture = out / 'fixture'
    shutil.copytree(FIXTURE, fixture)
    reader = cread.verified(ROOT, target)
    shutil.copy2(reader / 'kova_cread.h', fixture / 'src')
    shutil.copy2(stash / 'kstash.h', fixture / 'src')
    for tool in (clang, profdata, objcopy, cc):
        print(str(tool), sp.check_output([tool, '--version'], text=True).strip(), flush=True)
    for path in (runtime, reader / 'libkova_cread.a', stash / 'libkstash.a'):
        print(f'{digest(path)}  {path}', flush=True)

    env = dict(PATH=os.defpath, HOME=str(out), LC_ALL='C', SOURCE_DATE_EPOCH='1', KOVA_CACHE='0')
    if sys.platform == 'darwin':
        env['SDKROOT'] = sp.check_output(['/usr/bin/xcrun', '--show-sdk-path'], text=True).strip()
        print('SDKROOT:', env['SDKROOT'], flush=True)
    # The archive directories are build inputs, not part of the run image.
    libraries = [f'-L{reader}', f'-L{stash}']
    # Kova splits CC on spaces; put flags in scripts so paths are quoted once.
    driver = wrapper(out / 'cc', f'exec {shlex.join([str(cc), *libraries])} "$@"\n')
    train_cc = training_linker(out / 'train-cc', [driver], runtime)

    def build(directory, *, llvm=False, release=True, flags=(), probe=None, training=False):
        directory.mkdir()
        build_env = dict(env, CC=train_cc if training else driver, TMPDIR=str(directory))
        if llvm:
            # LLVM uses the IR filename as part of some private profile keys.
            build_env.update(KOVA_INTERNAL_LLVM_IR='core.ll', KOVA_INTERNAL_LLVM_CLANG=clang_wrapper(
                directory, clang, *flags, probe=probe, objcopy=objcopy if training else None))
        if training:
            build_env['KOVA_INTERNAL_LLVM_LINK_MAP'] = 'link-names'
        argv = build_command(kova, fixture, oracle=llvm, release=release)
        if not release:
            argv.insert(-1, '--internal-checked-heap')
        result = logged('build', argv, directory, build_env)
        if probe:
            expected = {'cap': b'reaches the 64 MiB read limit', 'import': b'unexpected import getpid'}
            if result.returncode != 1 or expected[probe] not in result.stderr:
                raise ValueError(f'{directory}: expected {expected[probe].decode()}')
        return None if result.returncode else directory / 'ship_route'

    def same(label, pair):
        sha = [digest(path) if path else None for path in pair]
        if all(sha):
            print(f'{label}: {"identical" if sha[0] == sha[1] else "DIFFERENT"} {sha}', flush=True)
        else:
            print(f'{label}: no binary pair {sha}', flush=True)
        return all(sha) and sha[0] == sha[1]

    success = True
    fault_line = next(i for i, line in enumerate((fixture / 'src/main.kova').read_text().splitlines(), 1)
                      if 'c::pilot_fault(' in line)
    location = f'src/main.kova:{fault_line}:'.encode()
    for llvm, lane in ((False, 'native'), (True, 'llvm')):
        pair = []
        for i in (1, 2):
            label = f'{lane}-{i}'
            binary = build(out / label, llvm=llvm)
            pair.append(binary)
            if binary:
                runtime_run(out / f'run-{label}', fixture, binary, runner)
            else:
                success = False
        success &= same(lane, pair)
        dev = build(out / f'{lane}-dev', llvm=llvm, release=False)
        if dev:
            fault = runtime_run(out / f'fault-{lane}', fixture, dev, runner, fault=True)
            reported = (fault.returncode != 0 and b'read or write of freed memory' in fault.stderr
                        and location in fault.stderr)
            print(f'{lane} fault report at the C call: {reported}', flush=True)
            success &= reported
        else:
            success = False

    trained, profiled = [], []
    for i in (1, 2):
        instrumented = build(out / f'instrument-{i}', llvm=True, training=True)
        if not instrumented:
            trained.append(None)
            profiled.append(None)
            continue
        trained.append(instrumented)
        work = out / f'train-{i}'
        stdout = runtime_run(work, fixture, instrumented, runner, train=True)
        profile = work / 'merged.profdata'
        sp.run([profdata, 'merge', 'parent.profraw', 'child.profraw', '-o', profile], cwd=work, env=env, check=True)
        binary = build(out / f'profile-use-{i}', llvm=True,
                       flags=(f'-fprofile-use={profile}', '-Werror=profile-instr-out-of-date',
                              '-Werror=profile-instr-unprofiled'))
        profiled.append(binary)
        if binary and runtime_run(out / f'run-profile-{i}', fixture, binary, runner) != stdout:
            raise ValueError('profile use changed the fixture result')
    success &= same('instrumented', trained)
    success &= same('profile-use', profiled)

    for probe in ('cap', 'import'):
        build(out / f'probe-{probe}', llvm=True, probe=probe)
    return 0 if success else 1


if __name__ == '__main__':
    sys.exit(main())
