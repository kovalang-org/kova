#!/usr/bin/env python3
"""The Windows lane: programs built on Linux, run on a Windows machine, judged on Linux.

  tools/windows_lane.py build DIR       the executables, and windows_run.py, which runs them there, in the new folder DIR
  tools/windows_lane.py judge RESULTS   judge what windows_run.py wrote

`gh workflow run tests.yml -f only=windows-arm64` (or `-f only=windows-x86_64`) runs the three steps (tools/gate/README.md "Windows").

Some of the programs are the lane's own (windows_fixtures.c), which check that it reports each kind of end right. Six are
Kova's: one alone (windows_hello/), one with C that calls it back (windows_program/), one of tasks and waits
(windows_tasks/), one of C's records (windows_records/), one that calls Windows by <windows.h> (windows_headers/), which
`kova` finds in the pinned llvm-mingw (llvm_mingw.py), and one of paths (windows_paths/). They are built in both modes and linked by lld-link, from the object
`kova` writes, with the runtime, the heap and `std`'s C that build_windows.py makes. `kova build` also links each one,
with the pinned llvm-mingw for programs with C, and Kova's own linker otherwise.
Another calls everything in the archives of the heap and `std`'s C (windows_check.c). Clang and lld-link build everything
with no Windows SDK. `$KOVA` names the compiler; without it the bootstrap seed builds this checkout's, in well under a
minute. The cases are windows_cases.py's.

Results are shown as a case's `expected.txt` shows a run and judged as the other target lanes are (target_cases.py), with
one program expected to fail.
"""

import argparse
import base64
from functools import cache
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

import build_windows
import cread
import dev_compiler
import llvm_mingw
import runtime_entries
import target_cases  # also puts tools/gate on the path
from executable import copy_executable
from bootstrap import seed
import case_snapshot
from case_program import streams
import seed_build
import workflow

DEFAULT = build_windows.DEFAULT
TOOLS = Path(__file__).resolve().parent


def shown(code, stdout=b'', stderr=b'', notes=()):
    """A run as `expected.txt` shows one, then a line for each note of windows_run.py's: all there is of a program that
    didn't start, whose `code` is None."""
    # No program here is given a temporary directory whose name could show.
    ran = b'' if code is None else streams((code, stdout, stderr), {'TMPDIR': '$TMPDIR'})
    return ran + ''.join(note + '\n' for note in notes).encode()


# What the Kova program prints, and what it does with an argument. The lines and names are those of its sources.
ROUTE = b'''from 1.5, 2.0
legs 3, stones 55
length 7.5, of which C counted 7.5
steepest 0.75
'''
PANIC = b'panic: division by zero at src/internal/walk.kova:45:22\n'
TRACE = b'''  in share        src/internal/walk.kova:45:22
  in on_half      src/internal/callbacks.kova:28:12
  in count_stones src/internal/walk.kova:41:12
  in on_leg       src/internal/callbacks.kova:21:26
  in walk         src/internal/walk.kova:21:24
  in main         src/main.kova:11:30
'''
HELLO_PANIC = b'panic: division by zero at hello.kova:7:18\n'
HELLO_TRACE = b'''  in share hello.kova:7:18
  in count hello.kova:13:16
  in main  hello.kova:21:33
'''
FAILED = 0xc0000409  # STATUS_STACK_BUFFER_OVERRUN, how Windows' C runtime ends a program that calls abort()


def checks():
    """What windows_check.c prints when all is well: a line for each check, in the order they are written."""
    source = (TOOLS / 'windows_check.c').read_text()
    lines = [f'ok   {check}' for check in re.findall(r'^    CHECK\((.*?)\);', source, re.M)]
    return '\r\n'.join([*lines, 'failures: 0', '']).encode()


TASKS = b'''computed 164177475000
piped 2001000
blocked 36
40 sleeps of 100 ms end together: true
an hour cut at 50 ms: timed out: the time limit of the `io` it went through has passed, true
one task fails: no such file or directory
two tokens differ: true
'''
# On a thread of its own, where the task's function is the first of Kova's.
TASKS_PANIC = b'panic: division by zero at src/main.kova:176:18\n'
TASKS_TRACE = b'  in share src/main.kova:176:18\n'
# The first line has sizes and offsets of Windows' own, by Clang.
# A char followed by MinGW's long double: 16-byte alignment on x86-64, 8 on arm64.
RECORDS = b'''layouts 32 28 12 1 8 14 6 8 4 64 %d 8 4
bits -8589932577, -8589931591, -8589931565
zeros 2 9 6, tight 1 2199023255552
shared 2.5, far 42, exact 0.5
back 1.75, 934.125
enum 4294967295, pairs -3.0
sizes 0 0
'''
# How `std::path` reads the paths that Windows' own answers are written down for.
PATHS = b'agreed 259, refused 3, no share 3, kept in its root 8, unlike 0\n'
# 60 to 100 by 20 to 50 is what the rectangles share; 2024-02-29 is 154,556 days and 7 ms after 1601-01-01, and a Thursday.
HEADERS = b'''rectangles true true: 60 20 100 50
point true true true
time true true: 133536384000070000, week day 4
pages 4096, blocks 65536, processors true
memory true true
page 48 true 4096 true
error 2, scaled 750
'''
# Windows' text is UTF-16 that nobody checks, so an argument may hold half of a surrogate pair.
ARGUMENTS = ['', 'two words', 'a "quote" and \\"', 'back\\slash\\', '\u00e4\u65e5\U0001f600', '\ud800', 'x' * 20000]


def said(argument):
    """What the program of tasks prints of `argument`."""
    return (f'{len(argument)} bytes\n' if len(argument) > 100 else f'[{argument}]\n').encode(errors='surrogatepass')


# One that recurses until its stack ends, on the main thread and, with large frames, in a task. A development build names the
# line in the panic too.
DEEP = '''panic: stack overflow at src/main.kova:153:12
  in dig  src/main.kova:153:12 \u00d7 N
  in main src/main.kova:13:37
'''.encode()
DEEP_TASK = '''panic: stack overflow at src/main.kova:163:12
  in dig_wide src/main.kova:163:12 \u00d7 N
'''.encode()


def deep(where):
    return f'panic: stack overflow in {where} (a development build names the line)\n'.encode()


PACKAGES = {'route': ('windows_program', '.', 'route.c'), 'hello': ('windows_hello', 'hello.kova', None),
            'tasks': ('windows_tasks', '.', 'nap.c'), 'records': ('windows_records', '.', 'records.c'),
            'headers': ('windows_headers', '.', None), 'paths': ('windows_paths', 'paths.kova', None)}
# Compare the direct lld-link link with what `kova build` writes with or without C.
LINKERS = {program: ('lld', 'own') if program in ('hello', 'paths') else ('lld', 'mingw') for program in PACKAGES}
MODES = ('development', 'release')
# The runs of each Kova program: the last of the run's name, its arguments, its exit code, what it writes to stdout and
# stderr, and what a development build does: the trace that it adds, or another panic with its own.
KOVA = {
    'route': [('', [], 0, ROUTE, b'', b''), ('_panic', ['alone'], FAILED, b'', PANIC, TRACE)],
    'hello': [('', [], 0, b'hello, 42\n', b'', b''), ('_panic', ['nobody'], FAILED, b'', HELLO_PANIC, HELLO_TRACE)],
    'tasks': [('', [], 0, TASKS, b'', b''), ('_panic', ['panic'], FAILED, b'', TASKS_PANIC, TASKS_TRACE),
              ('_deep', ['deep'], FAILED, b'', deep('main'), DEEP), ('_deep_task', ['deep-task'], FAILED, b'', deep('a task'), DEEP_TASK),
              ('_arguments', ARGUMENTS, 0, b''.join(said(a) for a in ARGUMENTS), b'', b'')],
    'records': [('', [], 0, RECORDS, b'', b'')],
    'paths': [('', [], 0, PATHS, b'', b'')],
    'headers': [('', [], 0, HEADERS, b'', b'')],
}


def suite_lines(cc, entries, mode):
    """Read the table Windows compiles, including the tests added by its headers, in execution order."""
    source = subprocess.check_output([*cc, *build_windows.suite_flags('conformance', mode), entries,
                                      '-E', '-P', 'lib/runtime/os/conformance_test.c'], cwd=build_windows.ROOT,
                                     env=build_windows.C_ENV, text=True)
    table, = re.findall(r'^\} tests\[\] = \{$(.*?)^\};$', source, re.M | re.S)
    lines = []
    for row in re.split(r'(?<=\}),\s*', table.strip().rstrip(',')):
        # Each initializer gives the name, the function and the reason (a string only for a test left out).
        match = re.fullmatch(r'\{\s*"(\w+)",\s*[^,]+,\s*(?:"([^"]*)"|[^"}]+)\s*\}', row)
        if not match:
            raise ValueError(f'unrecognized conformance test: {row}')
        name, why = match.groups()
        lines.append(f'{name}: left out, {why}' if why is not None else f'{name}: N checks')
    return [*lines, 'os conformance: N tests left out', 'os conformance: N checks passed']


def text(*lines):
    """The lines as the C library prints them on Windows."""
    return ''.join(f'{line}\r\n' for line in lines).encode()


@cache
def suites(target):
    """What each runtime test prints. The library host loads the DLL three times and runs it twice each time."""
    with tempfile.TemporaryDirectory() as scratch:
        cc = build_windows.cc(build_windows.unpack(scratch), build_windows.TARGETS[target].triple)
        entries = runtime_entries.flag(scratch)
        return {mode: {
            'conformance': text(*suite_lines(cc, entries, mode)),
            'stress': text('runtime stress: N rounds of N patterns on io and cpu groups in N s passed'),
            'absent': text('absent conformance: N checks passed'),
            'library': text(*['library conformance: N checks passed'] * 6),
        } for mode in MODES}


def in_mode(mode, stderr, developed):
    """What a run writes to stderr: `stderr`, and in a development build the trace `developed` after it, or a panic in its place."""
    if mode == 'release':
        return stderr
    return developed if developed.startswith(b'panic: ') else stderr + developed


# Each run: its executable, that one's arguments and what it must show. A fixture's executable has the name of its entry
# point in windows_fixtures.c.
DLL_PANIC = b'panic: NULL for `out`, where `cbs_store` takes a `Ptr<u32>` at src/cbs.kova:19:23\n'
SUITE_RUNS = {f'{suite}_{mode}': (suite, mode) for suite in build_windows.SUITES for mode in MODES}
RUNS = {
    'ordinary': ('ordinary', [], shown(3, b'to stdout\n', b'to stderr\n')),
    'exact_bytes': ('exact_bytes', [], shown(0xffffffff, bytes(range(256)), b'\xff\r\n\n\0')),
    'both_full': ('both_full', [], shown(0, b'o' * (1 << 20), b'e' * (1 << 20))),
    'crash': ('crash', [], shown(0xc0000005, b'before\n')),  # STATUS_ACCESS_VIOLATION
    'hang': ('hang', [], shown(1, b'waiting\n', notes=['stopped: time limit'])),
    'flood': ('flood', [], shown(1, b'x' * (1 << 20), notes=['stopped: output limit'])),
    'leaves_child': ('leaves_child', [], shown(0, b'started\n', notes=['left running: 1'])),
    'bad_image': ('bad_image', [], shown(None, notes=['not started: Windows error 193'])),  # ERROR_BAD_EXE_FORMAT
    'missing_dll': ('missing_dll', [], shown(0xc0000135)),  # STATUS_DLL_NOT_FOUND
    **{f'{program}_{mode}_{linker}{suffix}': (f'{program}_{mode}_{linker}', arguments,
                                                   shown(code, stdout, in_mode(mode, stderr, trace)))
       for program, runs in KOVA.items() for mode in MODES for linker in LINKERS[program]
       for suffix, arguments, code, stdout, stderr, trace in runs},
    'dll_from_c': ('c_host', [], shown(0)),
    'dll_from_kova': ('dll_host', [], shown(0)),
    'dll_host_fault': ('c_host', ['host'], shown(0xc0000005)),
    'dll_fault': ('c_host', ['dll'], shown(0xc0000005)),
    'dll_panic': ('c_host', ['panic'], shown(FAILED, b'', DLL_PANIC)),
    'archives': ('archives', [], shown(0, checks())),
    **{name: (name, [], None) for name in SUITE_RUNS},
    'wrong_expectation': ('ordinary', [], shown(3, b'to stdout', b'to stderr\n')),
}
FAILING = {'wrong_expectation': 'expects one line feed less than the program writes, to show that a difference fails'}

# The seconds a run has, but for the suites' (`windows_run.py`).
SECONDS, SUITE_SECONDS = 10, 120


def counted(name):
    """Whether the counts in the run's output are its own affair: those of a suite's checks, and of a stack's frames."""
    return name in SUITE_RUNS or '_deep' in name


# What the fixtures import.
KERNEL32 = '''CreateProcessA ExitProcess GetCommandLineA GetModuleFileNameA GetStdHandle Sleep WriteFile'''


def compiler(scratch, default=None):
    """This checkout's compiler, or a copy of `$KOVA`, and its environment: it has no runtime or std of its own, so that the
    runtime for Windows is put beside this one alone, and std's source is here."""
    folder = scratch / 'compiler'
    if named := os.environ.get('KOVA') or default:
        folder.mkdir()
        copy_executable(named, folder / 'kova')
    else:
        dev_compiler.provision()
        host = workflow.host_target()
        pin = seed_build.PUBLIC[host].manifest
        work = scratch / 'seed'
        work.mkdir()
        env = seed.environment(seed_build.location(pin), pin, work)
        # The C reader of this checkout, not the seed's.
        env.pop('LIBRARY_PATH')
        env.update(cread.release_env(TOOLS.parent, host))
        subprocess.run([env['KOVA'], 'build', '--no-cache', f'--out-dir={folder}', 'cmd/kova'], cwd=TOOLS.parent,
                       env=env, check=True)
    # The identity is of an install's own runtime, which nothing here links.
    return folder / 'kova', dict(os.environ, KOVA_SELFHOST_STD_SOURCE=str(TOOLS.parent / 'lib/std'),
                                 KOVA_SELFHOST_RUNTIME_BIN=str(folder), KOVA_SELFHOST_RUNTIME_ID='0' * 64)


# What the program of headers calls, beside what the linker knows of kernel32.dll.
CALLED = {
    'kernel32.dll': '''
        FileTimeToSystemTime GetSystemInfo GlobalMemoryStatusEx MulDiv SetLastError SystemTimeToFileTime VirtualAlloc
        VirtualFree VirtualQuery''',
    'user32.dll': 'IntersectRect OffsetRect PtInRect SetRect',
}
# `kova` reads a header for Windows as Clang does for MinGW, whose `long double` and packed records the archives' triple
# lacks. With a section for each function that Clang makes unwind tables in COMDATs that name no symbol: Kova's linker
# refuses them, and lld-link drops them.
RECORDS_ABI = ['-mms-bitfields', '-fno-function-sections', '-fno-data-sections']


class Kova:
    """The compiler, and the archives that its programs are linked with."""

    def __init__(self, scratch, default=None, *, target=DEFAULT):
        self.target = target
        self.scratch = scratch
        self.kova, self.env = compiler(scratch, default)
        # A case can override CC. Leave the prefixed driver where `kova` looks next.
        tools = llvm_mingw.programs()
        self.env['CC'] = str(tools / f'{self.target.mingw}-clang')
        self.env['PATH'] = os.pathsep.join((self.env['PATH'], str(tools)))
        self.headers = headers = build_windows.unpack(scratch)
        self.cc = [*build_windows.cc(headers, target.triple), '-O2', '-std=gnu11', '-Wall', '-Wextra', '-Werror']
        self.built = scratch / 'built'
        self.built.mkdir()
        build_windows.build(self.built, headers, [target.triple])
        build_windows.install(self.built, self.kova, target)

    def archives(self, runtime):
        """The archives to link, in the order they are looked through."""
        return [self.built / self.target.triple / f'libkova-{name}.a' for name in (f'runtime-{runtime}', 'std', 'heap', 'support')]

    def compile(self, source, *flags):
        made = self.scratch / f'{source.stem}.obj'
        subprocess.run([*self.cc, *flags, '-c', source, '-o', made], check=True)
        return made

    def check_refusals(self):
        # Disabling automatic exports does not suppress dllexport in a package's C.
        library = self.scratch / 'extra'
        shutil.copytree(TOOLS.parent / 'tests/cases/c-abi/c_callbacks', library)
        program = TOOLS / 'windows_program'
        missing = self.env | dict(CC='', PATH='')
        for package, env, flags, expected in [
            (program, missing, [], ('error[not-supported]', 'llvm-mingw', '$CC', f'{self.target.mingw}-clang', 'PATH')),
            (program, missing, ['--sanitize'], ('error[not-supported]', 'sanitizers', self.target.name)),
            (library, self.env, ['--static'], ('static library', '.lib', '.dll')),
        ]:
            ran = subprocess.run([self.kova, 'build', f'--target={self.target.name}', *flags, '.'],
                                 cwd=package, env=env, capture_output=True, text=True)
            if not ran.returncode or not all(word in ran.stderr for word in expected):
                raise SystemExit(f'{ran.args}: expected refusal naming {expected}, got {ran.stderr!r}')

        # Names that double as keywords in a definition file.
        with (library / 'src/cbs.kova').open('a') as source:
            source.write('\nexport c fn data() {}\n\nexport c fn exports() {}\n\nexport c fn library() {}\n')
        products = self.scratch / 'products'
        command = [self.kova, 'build', f'--target={self.target.name}', f'--out-dir={products}', '.']
        subprocess.run(command, cwd=library, env=self.env, check=True)

        def contents():
            return {p.name: p.read_bytes() for p in products.iterdir()}

        before = contents()
        if before.keys() != {'cbs.h', 'cbs.lib', 'cbs.dll'}:
            raise SystemExit(f'wrong library products: {list(before)}')
        source = library / 'walk.c'
        original = source.read_text()
        for name, directive in [
            ('extra', '__declspec(dllexport) void extra(void) {}'),
            ('DATA', '__declspec(dllexport) int DATA = 1;'),
            ('cbs_store', r'__asm__(".section .drectve\n.ascii \" -export:cbs_store=other.store\"\n.text");'),
            ('cbs_sort', r'__asm__(".section .drectve\n.ascii \" -export:cbs_sort=each\"\n.text");'),
        ]:
            source.write_text(f'{original}\n{directive}\n')
            ran = subprocess.run(command, cwd=library, env=self.env, capture_output=True, text=True)
            if not ran.returncode or not all(word in ran.stderr for word in (name, 'cbs.dll', 'dllexport')):
                raise SystemExit(f'{directive}: expected export refusal, got {ran.stderr!r}')
            if contents() != before:
                raise SystemExit(f'{directive}: failed build changed the published library')

    def build(self, program, mode, **env):
        folder, source, _ = PACKAGES[program]
        out = self.scratch / f'{program}_{mode}'
        subprocess.run([self.kova, 'build', f'--target={self.target.name}', f'--out-dir={out}',
                        *(['--release'] if mode == 'release' else []), source], cwd=TOOLS / folder, env=self.env | env, check=True)
        return out


def link(entry, to, *inputs):
    subprocess.run([build_windows.linker(), '/nologo', '/nodefaultlib', '/subsystem:console', f'/entry:{entry}', f'/out:{to}', *inputs], check=True)


def link_pairs(out, scratch, target=DEFAULT):
    """The Kova programs, each by lld-link and by `kova build`."""
    kova = Kova(scratch, target=target)
    kova.check_refusals()
    image, _ = build_windows.link_check(kova.built, kova.headers, target)
    imports = sorted((kova.built / 'obj').glob('*.lib'))  # as link_check leaves them
    tls = kova.built / 'obj' / f'{build_windows.TLS.stem}.o'
    called = []
    for dll, names in CALLED.items():
        definition = (scratch / f'called-{dll}').with_suffix('.def')
        definition.write_text(f'LIBRARY {dll}\nEXPORTS\n' + '\n'.join(names.split()) + '\n')
        called.append(definition.with_suffix('.lib'))
        build_windows.lld_link('/lib', '/nologo', target.machine, f'/def:{definition}', f'/out:{called[-1]}', cwd=scratch)
    for program, (folder, _, c) in PACKAGES.items():
        flags = [f'--target={target.mingw}', *RECORDS_ABI] if program == 'records' else []
        own = [kova.compile(TOOLS / folder / c, *flags)] if c else []
        for mode in MODES:
            made = scratch / f'{program}_{mode}.obj'
            kova.build(program, mode, KOVA_INTERNAL_OBJECT=str(made))
            # As Kova's linker does: 8 MiB for the first thread's stack, and no two functions made one.
            link('kova_entry', out / f'{program}_{mode}_lld.exe', '/stack:0x800000', '/opt:ref,noicf', made, *own,
                 tls, *kova.archives('dev' if mode == 'development' else 'release'), *imports,
                 *(called if program == 'headers' else []))
            driver = LINKERS[program][1]
            shutil.copy(kova.build(program, mode) / f'{program}.exe', out / f'{program}_{mode}_{driver}.exe')
    (out / 'archives.exe').write_bytes(image)
    return kova


def dll_hosts(kova, out):
    """Two DLLs together in both a C and a Kova program, one unloaded while its callers live on."""
    cases = TOOLS.parent / 'tests/cases/c-abi'
    host = TOOLS / 'windows_dll_host'
    for package in (cases / 'c_library_dlclose', cases / 'c_callbacks', host):
        subprocess.run([kova.kova, 'build', f'--target={kova.target.name}', f'--out-dir={out}', '.'],
                       cwd=package, env=kova.env, check=True)
    subprocess.run([kova.env['CC'], '-Wall', '-Wextra', '-Werror', '-static', '-DC_HOST', 'host.c',
                    '-o', out / 'c_host.exe'], cwd=host, check=True)


def build(out, target):
    out.mkdir(parents=True)
    out = out.absolute()
    lld = build_windows.linker()
    for tool in ('clang', lld):
        subprocess.run([tool, '--version'], check=True)

    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        for dll in ('kernel32', 'absent'):  # Windows has no absent.dll
            (scratch / f'{dll}.def').write_text(f'LIBRARY "{dll}.dll"\nEXPORTS\n' + '\n'.join(KERNEL32.split()) + '\n')
            subprocess.run([lld, '/lib', target.machine, f'/def:{scratch}/{dll}.def', f'/out:{scratch}/{dll}.lib'],
                           check=True)
        subprocess.run(['clang', '--no-default-config', f'--target={target.triple}', '-ffreestanding', '-O1',
                        '-Wall', '-Wextra', '-Werror', '-c', TOOLS / 'windows_fixtures.c', '-o', scratch / 'fixtures.obj'], check=True)
        kova = link_pairs(out, scratch, target)
        build_windows.link_suites(kova.built, kova.headers, out, target)
        dll_hosts(kova, out)
        for program in sorted({program for program, _, _ in RUNS.values()}):
            if not (out / f'{program}.exe').exists():
                entry = program if program not in ('bad_image', 'missing_dll') else 'ordinary'
                link(entry, out / f'{program}.exe', scratch / 'fixtures.obj',
                     scratch / ('absent.lib' if program == 'missing_dll' else 'kernel32.lib'))
    os.truncate(out / 'bad_image.exe', (out / 'bad_image.exe').stat().st_size // 2)
    # One at a time: some measure time, or the memory of the machine.
    (out / 'runs.json').write_text(json.dumps(dict(at_once=1, runs={
        name: dict(seconds=SUITE_SECONDS if name in SUITE_RUNS else SECONDS, program=f'{program}.exe',
                   arguments=arguments) for name, (program, arguments, _) in RUNS.items()}), indent=1))
    shutil.copy(TOOLS / 'windows_run.py', out)
    return 0


def judge(results, target=DEFAULT.name):
    rows = {}
    for line in results.read_text().splitlines():
        result = json.loads(line)
        name = result['name']
        wanted = RUNS[name][2]
        if name in SUITE_RUNS:
            suite, mode = SUITE_RUNS[name]
            wanted = shown(0, suites(target)[mode][suite])
        if name.startswith('records_'):
            wanted = wanted % (16 if target == 'windows-arm64' else 32)
        stdout, stderr = (base64.b64decode(result[s], validate=True) for s in ('stdout', 'stderr'))
        if counted(name):
            print(f'{name}:\n' + (stdout + stderr[:4000]).decode(errors='replace'))
            stdout = re.sub(rb'\b(?!0 checks)\d+(\.\d+)?\b', b'N', stdout)  # a test that checks nothing fails
            stderr = re.sub(rb'(?<= \xc3\x97 )\d+', b'N', stderr)
        actual = shown(result['exit'], stdout, stderr, result['notes'])
        rows[name] = {'case': name, 'status': 'pass'}
        if not case_snapshot.matches(wanted, actual):
            rows[name]['status'] = 'fail'
            try:
                case_snapshot.compare(name, wanted, actual)
            except ValueError as difference:
                print(str(difference)[:2000])
    exceptions = target_cases.Exceptions(failing=FAILING)
    problems = target_cases.judge(target, rows, exceptions, RUNS.keys())
    print(target_cases.tally(target, rows, exceptions))
    print(''.join(line + '\n' for line in problems), end='')
    return int(bool(problems))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=('build', 'judge'))
    parser.add_argument('path', type=Path)
    parser.add_argument('--target', choices=build_windows.TARGETS, default=DEFAULT.name)
    args = parser.parse_args()
    if args.command == 'build':
        return build(args.path, build_windows.TARGETS[args.target])
    return judge(args.path, args.target)


if __name__ == '__main__':
    sys.exit(main())
