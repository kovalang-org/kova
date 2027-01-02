#!/usr/bin/env python3
"""Build and run the runtime's conformance suite, `lib/runtime/os/conformance_test.c`, for each target.

  tools/runtime_conformance.py [--stress [SECONDS]] [--remote] [TARGET...]

The suite is the whole runtime, one translation unit as a program's, and a `main` that checks
what the OS layer promises (`lib/runtime/os/sys.h`), what its thick interface gives `std`, and
the processor's fiber switch. It is built four times, as the development runtime is (`-O2`, frame
pointers, traces) and as the release runtime is (`-O2`), each with automatic I/O selection (the
epoll backend where it runs) and with the thread backend, warnings as errors, and each build runs.

A TARGET is `host` (the default), built with `$CC` (default `cc`), `host-tsan` (the host's Clang
with ThreadSanitizer, which reports a hand-off whose atomics order nothing), `host-asan` (with
AddressSanitizer and UndefinedBehaviorSanitizer), `x86_64-linux-musl` or
`aarch64-linux-musl` (Clang and LLD with the static bundle's pinned libc), or `aarch64-macos`
(Clang and the macOS SDK; off Mac set SDKROOT and install ld64.lld). macOS builds target
`target::MACOS_MIN` unless the triple names a version. Linux builds run on Linux, under
qemu-user if the processor differs. macOS builds run on a matching Mac. Other builds only
compile and link. On a Mac with Xcode, `aarch64-ios-simulator` runs in a simulator that the run creates and
deletes, and `aarch64-ios`, a device's, only links. --remote runs the whole command on the Mac instead, through
`tools/remote_run.py --host macos --no-build` (KOVA_REMOTE_HOST). A missing emulator or
cross SDK prints "not run", as does --remote when the Mac can't be reached.
Exit status 1 when a build or a check fails, with what the compiler or the suite printed, or when a
TARGET is named twice. The last line counts the builds: `runtime conformance: P passed, B built
only, F failed, N not run`, each build of a target not run, or whose heap doesn't build, among the
last two.

Each build also runs `lib/runtime/os/library_test.c`, what a library's runtime does otherwise than a
program's, and one round of the stress suite, `lib/runtime/os/stress_test.c`: tasks that hand
data to each other through channels, groups, stops and mutexes, checking that each hand-off makes
the data visible and wakes its waiter. On Linux x86-64 the stress suite also runs on movable CPU
and I/O stacks, built with Clang as in the static release archive.

On Linux without a sanitizer `lib/runtime/os/linux/suspend_test.c` runs too, once: the stress suite's patterns
where tasks suspend over a transport of its own, with none of the epoll backend built.

`lib/runtime/os/absent_test.c` is built once, for the thread backend, with every subject a system may lack
absent (`lib/runtime/os/sys.h`) and memory that can't be denied, under the checking heap: over `prelude.h` with `os/absent/`'s files in place of the system's.

The target `browser-wasm` (Clang and wasm-ld) has a suite of its own, `lib/runtime/os/browser_test.c`, as the others'
needs threads and processes, and one for tasks, `browser_tasks_test.c`, with `suspend_test.c`'s patterns:
`tools/runtime_browser.py` builds both as the development runtime, the release one and with
the checking heap, and beside them `absent_test.c`, the tests of `core/`'s byte search, compare, copy and fill, and
`tools/std_c_test.c`, and runs each in node and in headless Chrome and Firefox. An engine that isn't on the PATH prints "not run".
With KOVA_TEST_SAFARI=1 on a Mac it runs them in a private WebKit view too.

aarch64-linux-android29 and x86_64-linux-android29 require the Android NDK (r28 or newer).
Select a matching API 29+ device with ANDROID_SERIAL and put adb on PATH, or pass
--android-build-only to compile and link without a device. The shell needs a writable
/data/local/tmp. Missing tools or a missing device are errors for these targets.

--stress runs only the stress suite, each build for SECONDS (default 10). Its verdict on weak memory
comes from an arm64 processor: qemu runs a guest on its host's memory order, so under qemu it checks
only the logic.
"""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack, contextmanager
from dataclasses import dataclass
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile

import build_android
import build_darwin
import build_runtime
import runtime_browser
from macos_target import MACOS_MIN
import runtime_entries

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = ROOT / 'lib/runtime'
# macOS uses the private runtime heap (`lib/runtime/os/posix/heap.h`): mimalloc under renamed symbols.
HEAP = ROOT / 'vendor/mimalloc'
SUITE = RUNTIME / 'os/conformance_test.c'
LIBRARY = RUNTIME / 'os/library_test.c'
STRESS = RUNTIME / 'os/stress_test.c'
SUSPEND = RUNTIME / 'os/linux/suspend_test.c'
ABSENT_SUITE = RUNTIME / 'os/absent_test.c'
FLAGS = ['-std=gnu11', '-pthread', '-Wall', '-Wextra', '-Werror', '-Wno-psabi', '-fno-math-errno',
         '-ffp-contract=off']
AUTO = '-DKOVA_INTERNAL_IO_AUTO=1'
BUILDS = {
    'dev': ['-O2', '-fno-omit-frame-pointer', '-DKOVA_TRACE=1', AUTO],
    'dev-threads': ['-O2', '-fno-omit-frame-pointer', '-DKOVA_TRACE=1'],
    'release': ['-O2', AUTO],
    'release-threads': ['-O2'],
}
# The files of a system that `os/absent/`'s take the place of.
SUBJECTS = ('files', 'fslock', 'testdata', 'streams', 'print', 'tty', 'net', 'roots', 'process', 'signal')
SANITIZERS = {
    'host-tsan': ['clang', '-g', '-fsanitize=thread'],
    'host-asan': ['clang', '-g', '-fsanitize=address,undefined', '-fno-sanitize-recover=all'],
}
TARGETS = ['host', *SANITIZERS, *build_runtime.PINS, *build_android.TARGETS, 'aarch64-macos', *build_darwin.IOS, build_runtime.BROWSER]
TIMEOUT = 120
NOT_RUN = 75


@dataclass
class Toolchain:
    cc: list
    prefix: list | None  # None: build only
    inputs: list
    env: dict | None = None
    heap: Path | None = None

    def compile(self, *args):
        # Its caller prints the command: output from the pool's threads could split a verdict's line.
        return subprocess.run([*map(str, (*self.cc, *args))], env=self.env, capture_output=True, text=True)

    def build_heap(self):
        # It is not held to the suite's warnings.
        return self.compile('-c', '-O2', '-w', '-fvisibility=hidden', '-DNDEBUG', '-include', HEAP / 'kova_names.h',
                            '-I', HEAP / 'include', '-o', self.heap, HEAP / 'src/static.c')


@contextmanager
def simulator():
    """An iPhone simulator of this run's own, booted, by its identifier."""
    def simctl(*args):
        return subprocess.check_output(['xcrun', 'simctl', *args], text=True).strip()

    runtimes = [r for r in json.loads(simctl('list', '--json', 'runtimes'))['runtimes']
                if r['isAvailable'] and r.get('platform') == 'iOS']
    if not runtimes:
        raise SystemExit('Xcode has no iOS simulator runtime')
    # The newest, and of two builds of it the plain one, whose name is the shorter.
    newest = max(runtimes, key=lambda r: ([int(n) for n in r['version'].split('.')], -len(r['identifier'])))
    phone = next(t['identifier'] for t in newest['supportedDeviceTypes'] if t['productFamily'] == 'iPhone')
    device = simctl('create', f'kova-conformance-{os.getpid()}', phone, newest['identifier'])
    try:
        print(f'simulator {device}: {phone}, iOS {newest["version"]}', flush=True)
        simctl('bootstatus', device, '-b')
        yield device
    finally:
        subprocess.run(['xcrun', 'simctl', 'shutdown', device], stderr=subprocess.DEVNULL)
        simctl('delete', device)


def musl(scratch, target, prefix):
    # The arm archive adds architecture-specific files to the common x86 kit.
    for triple in dict.fromkeys((build_runtime.TARGET, target)):
        path = ROOT / build_runtime.bundle(triple)
        if build_runtime.digest(path) != build_runtime.PINS[triple]:
            raise SystemExit(f'wrong SHA-256: {path}')
        print(f'{triple} inputs: {build_runtime.PINS[triple]}')
        with tarfile.open(path) as archive:
            archive.extractall(scratch, filter='data')
    resource = subprocess.check_output(['clang', '--no-default-config', '-print-resource-dir'],
                                       env=build_runtime.C_ENV, text=True).strip()
    cc = build_runtime.musl_cc(scratch, Path(resource) / 'include', target)
    bundle = scratch / target
    cc.extend(['-UNDEBUG', '-nostdlib', '-static', '-fuse-ld=lld', '-Wl,--gc-sections', bundle / 'crt1.o'])
    inputs = [bundle / name for name in ('libc.a', 'libzigc.a', 'libcompiler_rt.a')]
    return Toolchain(cc, prefix, inputs, env=build_runtime.C_ENV)


def absent_prelude():
    """`prelude.h`, by which every system lacks each subject it may, and can't deny memory."""
    text = re.sub(rf'#include "os/\w+/(?:{"|".join(SUBJECTS)})\.h"\n', '',
                  (RUNTIME / 'prelude.h').read_text(encoding='utf-8'))
    text = text.replace('#include "os/sys.h"\n', '#undef KOVA_SYS_CAN_DENY\n#define KOVA_SYS_CAN_DENY 0\n#include "os/sys.h"\n')
    return text + ''.join(f'#include "os/absent/{path.name}"\n' for path in sorted((RUNTIME / 'os/absent').iterdir()))


def android_device(target, cleanup):
    if not shutil.which('adb'):
        raise SystemExit('install Android SDK platform-tools and put adb on PATH')
    abi = build_android.TARGETS[target]
    got = subprocess.run(['adb', 'shell', 'getprop', 'ro.product.cpu.abi'], text=True, stdout=subprocess.PIPE)
    if got.returncode or got.stdout.strip() != abi:
        raise SystemExit(f'select an Android device or emulator for {abi} with ANDROID_SERIAL')
    api = subprocess.check_output(['adb', 'shell', 'getprop', 'ro.build.version.sdk'], text=True).strip()
    if not api.isdigit() or int(api) < 29:
        raise SystemExit(f'Android API 29 or newer required, got {api!r}')
    folder = subprocess.check_output(['adb', 'shell', 'mktemp', '-d', '/data/local/tmp/kova.XXXXXXXX'], text=True).strip()
    if not re.fullmatch(r'/data/local/tmp/kova\.[a-zA-Z0-9]+', folder):
        raise SystemExit(f'unexpected Android scratch directory: {folder!r}')
    cleanup.callback(subprocess.run, ['adb', 'shell', 'rm', '-r', folder], check=True)
    return folder


def runner(target, scratch):
    """The toolchain or a reason a cross run is unavailable."""
    machine = {'arm64': 'aarch64', 'amd64': 'x86_64'}.get(platform.machine(), platform.machine())
    if target in build_android.TARGETS:
        heap = scratch / f'{target}-heap.o'
        cc = build_android.compiler(build_android.toolchain(), target)
        return Toolchain([*cc, *build_android.HEAP, '-DKOVA_LINK_PRIVATE_HEAP=1', '-DKOVA_TEST_ANDROID=1'], None,
                         [heap, '-lm', *build_android.LINK], env=build_runtime.C_ENV, heap=heap)
    if target in build_runtime.PINS:
        arch = target.split('-')[0]
        prefix = [] if sys.platform == 'linux' else None
        if prefix is not None and arch != machine:
            qemu = shutil.which(f'qemu-{arch}-static') or shutil.which(f'qemu-{arch}')
            if qemu is None:
                return f'no qemu-{arch}-static or qemu-{arch}'
            prefix = [qemu]
        return musl(scratch / target, target, prefix)
    if target in build_darwin.IOS:
        if sys.platform != 'darwin':
            return 'needs a Mac with Xcode: --remote'
        name, triple = build_darwin.IOS[target]
        sdk = subprocess.check_output(['xcrun', '--sdk', name, '--show-sdk-path'], text=True).strip()
        heap = scratch / f'{target}-heap.o'
        # The simulator's identifier goes after these, once there is one (`main`).
        prefix = ['xcrun', 'simctl', 'spawn'] if target.endswith('-simulator') else None
        cc = ['xcrun', '--sdk', name, 'clang', '-target', triple, '-Werror=unguarded-availability', '-isysroot', sdk]
        return Toolchain(cc, prefix, [heap, '-framework', 'Security', '-framework', 'CoreFoundation'], heap=heap)
    if target == 'host' or target in SANITIZERS:
        cc = [*SANITIZERS[target]] if target in SANITIZERS else shlex.split(os.environ.get('CC') or 'cc')
        if sys.platform != 'darwin':
            return Toolchain(cc, [], ['-lm'])
        cc.append(f'-mmacosx-version-min={MACOS_MIN}')
        prefix = []
    else:
        match = re.fullmatch(r'(aarch64|x86_64)-macos(?:\.([0-9]+(?:\.[0-9]+)*))?', target)
        if not match:
            raise SystemExit(f'unsupported runtime target: {target} (one of: {", ".join(TARGETS)})')
        arch, version = match.groups()
        cc = ['clang', f'--target={arch}-apple-macos{version or MACOS_MIN}']
        prefix = [] if sys.platform == 'darwin' and arch == machine else None
    if sys.platform == 'darwin':
        sdk = subprocess.check_output(['xcrun', '--sdk', 'macosx', '--show-sdk-path'], text=True).strip()
    elif sdk := os.environ.get('SDKROOT'):
        cc.append('-fuse-ld=lld')
    else:
        return 'no macOS SDK (set SDKROOT or use --remote)'
    heap = scratch / f'{target}-heap.o'
    return Toolchain(cc + ['-isysroot', sdk], prefix, [heap, '-lm'], heap=heap)


def remote(args):
    """This command, less --remote, run on the Mac at this checkout's HEAD."""
    command = [sys.executable, str(ROOT / 'tools/remote_run.py'), '--host', 'macos', '--no-build', '--',
               'python3', 'tools/runtime_conformance.py', *args]
    code = subprocess.run(command, stdin=subprocess.DEVNULL).returncode
    if code == NOT_RUN and not any(a in build_android.TARGETS for a in args):
        print('not run (the Mac: see remote_run above)')
        return 0
    return code


def cpu_stacks(target):
    return target == build_runtime.TARGET or (target == 'host' and sys.platform == 'linux' and platform.machine() == 'x86_64')


def suspends(target):
    """Whether `SUSPEND` runs for TARGET."""
    return target in build_runtime.PINS or target == 'host' and sys.platform == 'linux'


def run_suite(command, suite, scratch, timeout):
    # The first race ends the run: a broken lock can report races for longer than the timeout.
    with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, cwd=scratch, env={'TSAN_OPTIONS': 'halt_on_error=1', **os.environ}) as child:
        # The OS suite forks one child per test, each with its own 100 s alarm. On a busy Mac their
        # sum can exceed the watchdog. Renew it only for completed tests, not arbitrary output.
        finished = set()
        while True:
            try:
                out, err = child.communicate(timeout=timeout)
                return subprocess.CompletedProcess(command, child.returncode, out, err)
            except subprocess.TimeoutExpired as late:
                # communicate retains all output across retries, as bytes even in text mode.
                now = set(re.findall(rb'^(\w+): \d+ checks\n', late.stdout or b'', re.M))
                if suite != SUITE or not now - finished:
                    child.kill()
                    raise
                finished = now


def main(args):
    seconds = None
    if '--remote' in args:
        return remote([a for a in args if a != '--remote'])
    if args[:1] == ['--stress']:
        args = args[1:]
        seconds = 10.0
        if args and args[0].replace('.', '', 1).isdigit():
            seconds = float(args.pop(0))
    android_build_only = '--android-build-only' in args
    targets = [a for a in args if a != '--android-build-only'] or ['host']
    if android_build_only and not any(t in build_android.TARGETS for t in targets):
        raise SystemExit('--android-build-only needs an Android target')
    if len(set(targets)) < len(targets):  # its builds would share their paths and race
        print('a target named twice: ' + ' '.join(targets))
        return 1
    # Without --stress, one round of the stress suite runs too, so that it keeps building.
    suites = [(SUITE, []), (LIBRARY, []), (STRESS, ['0'])] if seconds is None else [(STRESS, [str(seconds)])]
    timeout = TIMEOUT if seconds is None else seconds + TIMEOUT
    passed = built_only = failed = not_run = 0
    with (ExitStack() as cleanup, tempfile.TemporaryDirectory(prefix='kova-conformance-') as scratch,
          ThreadPoolExecutor(max_workers=min(4, os.cpu_count() or 1)) as pool):
        jobs = []
        devices = {}
        # A copy of the runtime's two root files, whose `#include`s find each other first.
        absent = Path(scratch) / 'absent'
        absent.mkdir()
        common = [*FLAGS, runtime_entries.flag(scratch)]
        (absent / 'prelude.h').write_text(absent_prelude(), encoding='utf-8')
        shutil.copy(RUNTIME / 'object.c', absent)
        for target in targets:
            if target == build_runtime.BROWSER:
                if seconds is None:
                    counts = runtime_browser.conformance(
                        target, Path(scratch), absent, runner('host', Path(scratch) / 'native'), TIMEOUT)
                    passed, failed, not_run = map(sum, zip(counts, (passed, failed, not_run)))
                else:  # One thread, and no task there waits yet.
                    print(f'{target} not run (the stress suite needs tasks)')
                    not_run += len(BUILDS)
                continue
            how = runner(target, Path(scratch))
            each = len(suites) * len(BUILDS) + cpu_stacks(target) + (seconds is None and 1 + suspends(target))
            label = '' if target == 'host' else target + ' '
            if isinstance(how, str):
                print(f'{label}not run ({how})')
                not_run += each
                continue
            if target in build_android.TARGETS and not android_build_only:
                devices[target] = android_device(target, cleanup)
                how.prefix = ['adb', 'shell']
            if target in build_darwin.IOS and how.prefix:
                how.prefix.append(cleanup.enter_context(simulator()))
            if how.heap:
                built = how.build_heap()
                print('$', shlex.join(built.args), flush=True)
                if built.returncode != 0:
                    print(f'{label}heap does not build\n{built.stdout}{built.stderr}', end='')
                    failed += each
                    continue
            for suite, argv in suites:
                modes = BUILDS
                if suite == STRESS and cpu_stacks(target):
                    modes = {**modes, 'cpu-stacks': [*BUILDS['release'], '-DKOVA_CPU_FIBERS=1']}
                for name, flags in modes.items():
                    exe = str(Path(scratch) / f'{target}-{suite.stem}-{name}')
                    if suite == SUITE and how.prefix and target == 'aarch64-linux-musl':
                        flags = [*flags, '-DKOVA_TEST_QEMU=1']
                    # The host CC may not support switching stacks (e.g. GCC 12).
                    compiler = Toolchain(['clang'], [], how.inputs) if name == 'cpu-stacks' and target == 'host' else how
                    built = pool.submit(compiler.compile, *common, *flags, '-I', RUNTIME, '-o', exe, suite, *how.inputs)
                    jobs.append((target, name, how.prefix, exe, suite, argv, built))
            if seconds is None and suspends(target):
                exe = str(Path(scratch) / f'{target}-{SUSPEND.stem}')
                built = pool.submit(how.compile, *common, *BUILDS['dev-threads'], '-I', RUNTIME, '-o', exe, SUSPEND, *how.inputs)
                jobs.append((target, 'dev', how.prefix, exe, SUSPEND, [], built))
            if seconds is None:
                # What the system's shared files keep for a subject that is absent goes unused.
                exe = str(Path(scratch) / f'{target}-absent')
                built = pool.submit(how.compile, *common, '-Wno-unused-function', *BUILDS['dev-threads'], '-I', absent,
                                    '-I', RUNTIME, '-o', exe, ABSENT_SUITE, *how.inputs)
                jobs.append((target, 'dev-threads', how.prefix, exe, ABSENT_SUITE, [], built))
        for target, mode, prefix, exe, suite, argv, built in jobs:
            name = f'{target} {mode}'
            built = built.result()
            print('$', shlex.join(built.args), flush=True)
            if built.returncode != 0:
                print(f'{name}: {suite.name} does not build\n{built.stdout}{built.stderr}', end='')
                failed += 1
                continue
            if prefix is None:
                if target in build_android.TARGETS:
                    where = 'Android'
                elif target in build_darwin.IOS:
                    where = 'a device'
                else:
                    where = 'a Mac: --remote' if '-macos' in target else 'Linux'
                print(f'{name}: {suite.name} builds (runs on {where})')
                built_only += 1
                continue
            if target in devices:
                folder = devices[target]
                subprocess.run(['adb', 'push', exe, folder + '/'], check=True)
                exe = f'cd {folder} && TMPDIR={folder} ./{Path(exe).name}'
            command = [*prefix, exe, *argv]
            print('$', shlex.join(command), flush=True)
            try:
                ran = run_suite(command, suite, scratch, timeout)
            except subprocess.TimeoutExpired as late:
                # What it wrote before it was stopped (its stdout as far as it flushed), which says where.
                wrote = ''.join(out if isinstance(out, str) else out.decode(errors='replace')
                                for out in (late.stdout, late.stderr) if out).rstrip()
                print(f'{name}: {suite.name} ran {timeout:g} s without finishing a test' + (f'; it wrote:\n{wrote}' if wrote else ''))
                failed += 1
                continue
            print(f'{name}: {ran.stdout}{ran.stderr}', end='')
            if ran.returncode < 0:
                print(f'{name}: ended by signal {-ran.returncode}')
            verdict = (r'os conformance: [1-9]\d* checks passed' if suite == SUITE else
                       r'library conformance: [1-9]\d* checks passed' if suite == LIBRARY else
                       r'runtime suspend: every pattern passed' if suite == SUSPEND else
                       r'absent conformance: [1-9]\d* checks passed' if suite == ABSENT_SUITE else
                       r'runtime stress: [1-9]\d* rounds? of [1-9]\d* patterns on io and cpu groups in .* s passed')
            if ran.returncode or not re.search(f'^{verdict}$', ran.stdout, re.M):
                print(f'{name}: {suite.name} failed (exit {ran.returncode}, expected a passing verdict)')
                failed += 1
            else:
                print(f'runtime passed: {target} {suite.name} {mode}')
                passed += 1
    print(f'runtime conformance: {passed} passed, {built_only} built only, {failed} failed, {not_run} not run')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
