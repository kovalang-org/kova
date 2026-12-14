#!/usr/bin/env python3
"""Build and run the runtime's conformance suite, `lib/runtime/os/conformance_test.c`, for each target.

  tools/runtime_conformance.py [--stress [SECONDS]] [--tsan] [--remote] [TARGET...]

The suite is the whole runtime, one translation unit as a program's, and a `main` that checks
what the OS layer promises (`lib/runtime/os/sys.h`), what its thick interface gives `std`, and
the processor's fiber switch. It is built four times, as the development runtime is (`-O0`,
traces) and as the release runtime is (`-O2`), each with automatic I/O selection (the epoll
backend where it runs) and with the thread backend, warnings as errors, and each build runs.

A TARGET is `host` (the default), built with `$CC` (default `cc`; on macOS for the runtime's
deployment target, `src/target.zig`'s `macos_min`) and run here, or a Zig triple such as `aarch64-linux-musl`, built with
`zig cc -target TRIPLE` (a musl triple links static). A Linux triple runs on Linux: here when its
processor is this machine's, else under `qemu-<arch>-static` user-mode emulation; on another OS its
builds are only compiled and linked. A macOS triple (`aarch64-macos`, given that deployment target
unless it names one) runs on a Mac whose processor it is; elsewhere its builds are only compiled
and linked, which still finds the runtime naming what macOS lacks. --remote runs the whole command on the Mac instead, through
`tools/remote_run.py --host macos --no-build` (KOVA_REMOTE_HOST). A target whose `zig` or qemu
is missing prints "not run" and doesn't fail, as does --remote when the Mac can't be reached.
Exit status 1 when a build or a check fails, with what the compiler or the suite printed, or when a
TARGET is named twice. The last line counts the builds: `runtime conformance: P passed, B built
only, F failed, N not run`, each build of a target not run, or whose heap doesn't build, among the
last two.

Each build also runs one round of the stress suite, `lib/runtime/os/stress_test.c`: tasks that hand
data to each other through channels, groups, stops and mutexes, checking that each hand-off makes
the data visible and wakes its waiter. --stress runs only the stress suite, each build for SECONDS
(default 10). Its verdict on weak memory comes from an arm64 processor: qemu runs a guest on its
host's memory order, so under qemu it checks only the logic. --tsan builds with
`clang -fsanitize=thread` (host only), which reports a hand-off whose atomics order nothing.
"""

from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = ROOT / 'lib/runtime'
# macOS uses the private runtime heap (`lib/runtime/os/posix/heap.h`): mimalloc under renamed symbols.
HEAP = ROOT / 'vendor/mimalloc'
SUITE = RUNTIME / 'os/conformance_test.c'
STRESS = RUNTIME / 'os/stress_test.c'
FLAGS = ['-std=gnu11', '-pthread', '-Wall', '-Wextra', '-Werror', '-Wno-psabi', '-fno-math-errno',
         '-ffp-contract=off']
AUTO = '-DKOVA_INTERNAL_IO_AUTO=1'
BUILDS = {
    'dev': ['-O0', '-DKOVA_TRACE=1', AUTO],
    'dev-threads': ['-O0', '-DKOVA_TRACE=1'],
    'release': ['-O2', AUTO],
    'release-threads': ['-O2'],
}
TIMEOUT = 120
# The oldest macOS Kova supports, as `src/target.zig` names it.
MACOS_MIN = re.search(r'^pub const macos_min = "(.+)";$', (ROOT / 'src/target.zig').read_text(), re.M)[1]
NOT_RUN = 75


def runner(target):
    """(compiler argv, prefix argv to run the program, or None to build only) for `target`, or a reason it can't
    be built here."""
    if target == 'host':
        cc = shlex.split(os.environ.get('CC') or 'cc')
        return (cc + [f'-mmacosx-version-min={MACOS_MIN}'] if sys.platform == 'darwin' else cc), []
    zig = shutil.which('zig')
    if zig is None:
        return 'no zig'
    arch, os_name = target.split('-')[:2]
    machine = {'arm64': 'aarch64', 'amd64': 'x86_64'}.get(platform.machine(), platform.machine())
    if os_name.startswith('macos'):
        if os_name == 'macos':
            target += '.' + MACOS_MIN
        here = sys.platform == 'darwin' and arch == machine
        return [zig, 'cc', '-target', target], [] if here else None
    if sys.platform != 'linux':
        return [zig, 'cc', '-target', target], None
    if arch == machine:
        return [zig, 'cc', '-target', target], []
    qemu = shutil.which(f'qemu-{arch}-static') or shutil.which(f'qemu-{arch}')
    if qemu is None:
        return f'no qemu-{arch}-static'
    return [zig, 'cc', '-target', target], [qemu]


def remote(args):
    """This command, less --remote, run on the Mac at this checkout's HEAD."""
    command = [sys.executable, str(ROOT / 'tools/remote_run.py'), '--host', 'macos', '--no-build', '--',
               'python3', 'tools/runtime_conformance.py', *args]
    code = subprocess.run(command, stdin=subprocess.DEVNULL).returncode
    if code == NOT_RUN:
        print('not run (the Mac: see remote_run above)')
        return 0
    return code


def build(cc, flags, exe, suite, inputs):
    return subprocess.run([*cc, *FLAGS, *flags, '-I', str(RUNTIME), '-o', exe, str(suite), *inputs, '-lm'],
                          capture_output=True, text=True)


def heap(cc, out):
    """macOS's runtime heap as `build.zig` compiles it, an object of its own: it isn't held to the suite's warnings."""
    return subprocess.run([*cc, '-c', '-O2', '-w', '-fvisibility=hidden', '-DNDEBUG', '-include', str(HEAP / 'kova_names.h'),
                           '-I', str(HEAP / 'include'), '-o', out, str(HEAP / 'src/static.c')], capture_output=True, text=True)


def main(args):
    seconds = None
    if '--remote' in args:
        return remote([a for a in args if a != '--remote'])
    tsan = '--tsan' in args
    args = [a for a in args if a != '--tsan']
    if args[:1] == ['--stress']:
        args = args[1:]
        seconds = 10.0
        if args and args[0].replace('.', '', 1).isdigit():
            seconds = float(args.pop(0))
    targets = args or ['host']
    if len(set(targets)) < len(targets):  # its builds would share their paths and race
        print('a target named twice: ' + ' '.join(targets))
        return 1
    if tsan and targets != ['host']:
        print('--tsan builds for the host only')
        return 1
    # Without --stress, one round of the stress suite runs too, so that it keeps building.
    suites = [(SUITE, []), (STRESS, ['0'])] if seconds is None else [(STRESS, [str(seconds)])]
    timeout = TIMEOUT if seconds is None else seconds + TIMEOUT
    passed = built_only = failed = not_run = 0
    with tempfile.TemporaryDirectory(prefix='kova-conformance-') as scratch:
        jobs = []
        for target in targets:
            how = runner(target)
            label = '' if target == 'host' else target + ' '
            if isinstance(how, str):
                print(f'{label}not run ({how})')
                not_run += len(suites) * len(BUILDS)
                continue
            cc, prefix = how
            if tsan:
                cc = ['clang', '-fsanitize=thread', '-g']
            inputs = []
            if (sys.platform == 'darwin') if target == 'host' else target.split('-')[1].startswith('macos'):
                inputs = [str(Path(scratch) / f'{target}-heap.o')]
                built = heap(cc, inputs[0])
                if built.returncode != 0:
                    print(f'{label}heap does not build\n{built.stdout}{built.stderr}', end='')
                    failed += len(suites) * len(BUILDS)
                    continue
            for suite, argv in suites:
                for name, flags in BUILDS.items():
                    exe = str(Path(scratch) / f'{target}-{suite.stem}-{name}')
                    jobs.append((label + name, prefix, exe, cc, flags, suite, argv, inputs))
        with ThreadPoolExecutor(max_workers=min(4, os.cpu_count() or 1)) as pool:
            builds = [pool.submit(build, cc, flags, exe, suite, inputs) for _, _, exe, cc, flags, suite, _, inputs in jobs]
            for (name, prefix, exe, _, _, suite, argv, _), built in zip(jobs, builds):
                built = built.result()
                if built.returncode != 0:
                    print(f'{name}: {suite.name} does not build\n{built.stdout}{built.stderr}', end='')
                    failed += 1
                    continue
                if prefix is None:
                    where = 'a Mac: --remote' if '-macos' in Path(exe).name else 'Linux'
                    print(f'{name}: {suite.name} builds (runs on {where})')
                    built_only += 1
                    continue
                try:
                    ran = subprocess.run([*prefix, exe, *argv], stdin=subprocess.DEVNULL, capture_output=True,
                                         text=True, cwd=scratch, timeout=timeout)
                except subprocess.TimeoutExpired as late:
                    # What it wrote before it was stopped (its stdout as far as it flushed), which says where.
                    wrote = ''.join(out if isinstance(out, str) else out.decode(errors='replace')
                                    for out in (late.stdout, late.stderr) if out).rstrip()
                    print(f'{name}: {suite.name} ran past {timeout:g} s' + (f'; it wrote:\n{wrote}' if wrote else ''))
                    failed += 1
                    continue
                print(f'{name}: {ran.stdout}{ran.stderr}', end='')
                if ran.returncode < 0:
                    print(f'{name}: ended by signal {-ran.returncode}')
                failed += ran.returncode != 0
                passed += ran.returncode == 0
    print(f'runtime conformance: {passed} passed, {built_only} built only, {failed} failed, {not_run} not run')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
