#!/usr/bin/env python3
"""The Windows lane: programs built on Linux, run on a Windows x86-64 machine, judged on Linux.

  tools/windows_lane.py build DIR       the executables, and windows_run.py, which runs them there, in the new folder DIR
  tools/windows_lane.py judge RESULTS   judge what windows_run.py wrote

`gh workflow run tests.yml -f only=windows-x86_64` runs the three steps (tools/gate/README.md "Windows").

Some of the programs are the lane's own (windows_fixtures.c), which check that it reports each kind of end right. Six are
Kova's: one alone (windows_hello/), one with C that calls it back (windows_program/), one of tasks and waits
(windows_tasks/), one of C's records (windows_records/), one that calls Windows by <windows.h> (windows_headers/),
which `kova` finds in the pinned llvm-mingw (llvm_mingw.py), and one of paths (windows_paths/). They are built
in both modes and linked with the runtime, the heap and `std`'s C that build_windows.py makes.
Each is linked twice: by lld-link, from the object `kova` writes, and by Kova's own linker, from its rows. The same two
link the program that calls everything in the archives of the heap and `std`'s C (windows_check.c), which has the
thread-local storage. Clang and lld-link build everything with no Windows SDK. `$KOVA` names the compiler; without it the
bootstrap seed builds this checkout's, in well under a minute.

Results are shown as a case's `expected.txt` shows a run and judged as the other target lanes are (target_cases.py), with
one program expected to fail.
"""

import argparse
import base64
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
import target_cases  # also puts tools/gate on the path
from bootstrap import seed
import case_snapshot
from case_program import streams
import seed_build
import workflow

LANE = 'windows-x86_64'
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
RECORDS = b'''layouts 32 28 12 1 8 14 6 8 4 64 32 8 4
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


# How each Kova program is linked, which is also in its executable's name.
LINKERS = ('lld', 'own')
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


def suite_lines():
    """What the runtime's conformance suite prints when all is well, with N for each number: a line for each test, those that
    Windows has no use for by name with the reason, in the order they are written."""
    runtime = TOOLS.parent / 'lib/runtime/os'
    test = r'(POSIX_)?TEST\((\w+)(?:, "([^"]*)")?\)'
    table, = re.findall(r'^\} tests\[\] = \{$(.*?)^\};$', (runtime / 'conformance_test.c').read_text(), re.M | re.S)
    # Those of a backend that Windows doesn't have.
    table = re.sub(r'(?s)#if[^\n]*KOVA_INTERNAL_IO_EPOLL.*?#endif', '', table)
    tests = ''.join((runtime / f'windows/{name}.h').read_text() for name in ('test', 'test_files', 'test_streams', 'test_process', 'test_net'))
    own = ' '.join(re.findall(r'(?m)^#define (?:WALK|SYSTEM|FILE|STREAM|PROCESS|NET)_TESTS (.*)$', tests))
    found = [*re.findall(test, table), *re.findall(test, own)]
    lines = [f'{name}: left out, {why}' if posix else f'{name}: N checks' for posix, name, why in found]
    return [*lines, 'os conformance: N tests left out', 'os conformance: N checks passed']


def text(*lines):
    """The lines as the C library prints them on Windows."""
    return ''.join(f'{line}\r\n' for line in lines).encode()


# The runtime's own tests, by the name build_windows.py gives them, and what each prints. The host of the library, a
# DLL, loads it three times and runs it twice each time, the C library's count going on in each.
SUITES = {
    'conformance': text(*suite_lines()),
    'stress': text('runtime stress: N rounds of N patterns on io and cpu groups in N s passed'),
    'absent': text('absent conformance: N checks passed'),
    'library': text(*['library conformance: N checks passed'] * 6),
}


def in_mode(mode, stderr, developed):
    """What a run writes to stderr: `stderr`, and in a development build the trace `developed` after it, or a panic in its place."""
    if mode == 'release':
        return stderr
    return developed if developed.startswith(b'panic: ') else stderr + developed


# Each run: its executable, that one's arguments and what it must show. A fixture's executable has the name of its entry
# point in windows_fixtures.c.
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
       for program, runs in KOVA.items() for mode in MODES for linker in LINKERS
       for suffix, arguments, code, stdout, stderr, trace in runs},
    **{f'archives_{linker}': (f'archives_{linker}', [], shown(0, checks())) for linker in LINKERS},
    **{f'{suite}_{mode}': (f'{suite}_{mode}', [], shown(0, printed)) for suite, printed in SUITES.items() for mode in MODES},
    'wrong_expectation': ('ordinary', [], shown(3, b'to stdout', b'to stderr\n')),
}
FAILING = {'wrong_expectation': 'expects one line feed less than the program writes, to show that a difference fails'}

# The seconds a run has, but for the suites' (`windows_run.py`).
SECONDS, SUITE_SECONDS = 10, 120


def counted(name):
    """Whether the counts in the run's output are its own affair: those of a suite's checks, and of a stack's frames."""
    return RUNS[name][0].rpartition('_')[0] in SUITES or '_deep' in name


# What the fixtures import.
KERNEL32 = '''CreateProcessA ExitProcess GetCommandLineA GetModuleFileNameA GetStdHandle Sleep WriteFile'''


def compiler(scratch):
    """The command of `$KOVA`, or of this checkout's compiler, and its environment."""
    if named := os.environ.get('KOVA'):
        return Path(named).absolute(), dict(os.environ)
    # Built once and by the seed, it has no runtime or std of its own: an object needs none, and std's source is here.
    dev_compiler.provision()
    host = workflow.host_target()
    pin = seed_build.PUBLIC[host].manifest
    work = scratch / 'seed'
    work.mkdir()
    env = seed.environment(seed_build.location(pin), pin, work)
    # The C reader of this checkout, not the seed's.
    env.pop('LIBRARY_PATH')
    env.update(cread.release_env(TOOLS.parent, host))
    subprocess.run([env['KOVA'], 'build', '--no-cache', f'--out-dir={scratch}/compiler', 'cmd/kova'], cwd=TOOLS.parent,
                   env=env, check=True)
    return scratch / 'compiler/kova', dict(os.environ, KOVA_SELFHOST_STD_SOURCE=str(TOOLS.parent / 'lib/std'))


PACKAGES = {'route': ('windows_program', '.', 'route.c'), 'hello': ('windows_hello', 'hello.kova', None),
            'tasks': ('windows_tasks', '.', 'nap.c'), 'records': ('windows_records', '.', 'records.c'),
            'headers': ('windows_headers', '.', None), 'paths': ('windows_paths', 'paths.kova', None)}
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
RECORDS_ABI = ['--target=x86_64-w64-mingw32', '-mms-bitfields', '-fno-function-sections', '-fno-data-sections']


class Kova:
    """The compiler, and the archives that its programs are linked with."""

    def __init__(self, scratch):
        self.scratch = scratch
        self.kova, self.env = compiler(scratch)
        self.headers = headers = build_windows.unpack(scratch)
        self.cc = [*build_windows.cc(headers, build_windows.X64), '-O2', '-std=gnu11', '-Wall', '-Wextra', '-Werror']
        self.built = scratch / 'built'
        self.built.mkdir()
        build_windows.build(self.built, headers, [build_windows.X64])
        self.archives_image, _ = build_windows.link_check(self.built, headers)
        self.imports = sorted((self.built / 'obj').glob('*.lib'))  # as link_check leaves them
        self.tls = self.built / 'obj' / f'{build_windows.TLS.stem}.o'

    def archives(self, runtime):
        """The archives to link, in the order they are looked through: `runtime` is its mode, or None for none."""
        return [self.built / build_windows.X64 / f'libkova-{name}.a' for name in (*([f'runtime-{runtime}'] if runtime else []),
                                                                                  'std', 'heap', 'support')]

    def compile(self, source, *flags):
        made = self.scratch / f'{source.stem}.obj'
        subprocess.run([*self.cc, *flags, '-c', source, '-o', made], check=True)
        return made

    def archive(self, made):
        build_windows.lld_link('/lib', '/nologo', f'/out:{made.stem}.a', made, cwd=self.scratch)
        return made.with_suffix('.a')

    def build(self, program, mode, out, plan=None):
        """What `kova` writes for `program`: its object, or the executable its linker makes by the lines of `plan`."""
        folder, source, _ = PACKAGES[program]
        env = dict(self.env, KOVA_INTERNAL_OBJECT=str(out))
        if program == 'headers':
            env['CC'] = str(llvm_mingw.programs() / 'x86_64-w64-mingw32-clang')
        if plan:
            (self.scratch / 'plan').write_text(plan)
            env['KOVA_INTERNAL_RUNTIME'] = str(self.scratch / 'plan')
        subprocess.run([self.kova, 'build', '--target=windows-x86_64', f'--out-dir={self.scratch}/{mode}',
                        *(['--release'] if mode == 'release' else []), source], cwd=TOOLS / folder, env=env, check=True)
        return out


def plan(archives, imports=None):
    """What `kova`'s linker is told where it has no runtime installed (`KOVA_INTERNAL_RUNTIME`, src/native_link.kova).
    `imports` are by DLL, beside those the linker knows itself."""
    return '\n'.join(['entry kova_entry', *(f'archive {a}' for a in archives),
                      *(f'import {dll} {" ".join(names.split())}' for dll, names in (imports or {}).items())])


def link(entry, to, *inputs):
    subprocess.run([build_windows.linker(), '/nologo', '/nodefaultlib', '/subsystem:console', f'/entry:{entry}', f'/out:{to}', *inputs], check=True)


def link_pairs(out, scratch):
    """The Kova programs and the archives' check, each by lld-link and by Kova's linker, in the folder `out`."""
    kova = Kova(scratch)
    c = {program: kova.compile(TOOLS / folder / file, *(RECORDS_ABI if program == 'records' else [])) for program, (folder, _, file) in PACKAGES.items() if file}
    called = []
    for dll, names in CALLED.items():
        definition = (scratch / f'called-{dll}').with_suffix('.def')
        definition.write_text(f'LIBRARY {dll}\nEXPORTS\n' + '\n'.join(names.split()) + '\n')
        called.append(definition.with_suffix('.lib'))
        build_windows.lld_link('/lib', '/nologo', '/machine:x64', f'/def:{definition}', f'/out:{called[-1]}', cwd=scratch)
    for mode in MODES:
        archives = kova.archives('dev' if mode == 'development' else 'release')
        for program in KOVA:
            own = [c[program]] if program in c else []
            made = kova.build(program, mode, scratch / f'{program}_{mode}.obj')
            # As Kova's linker does: 8 MiB for the first thread's stack, and no two functions made one.
            link('kova_entry', out / f'{program}_{mode}_lld.exe', '/stack:0x800000', '/opt:ref,noicf', made, *own,
                 kova.tls, *archives, *kova.imports, *(called if program == 'headers' else []))
            kova.build(program, mode, out / f'{program}_{mode}_own.exe', plan([*archives, *(kova.archive(o) for o in own)], CALLED if program == 'headers' else None))
    (out / 'archives_lld.exe').write_bytes(kova.archives_image)
    # Nothing of the Kova program is reached from this entry, so none of it is in the executable.
    kova.build('hello', 'release', out / 'archives_own.exe',
               plan([kova.archive(kova.compile(build_windows.ROOT / build_windows.CHECK)), *kova.archives(None)],
                    build_windows.CHECK_IMPORTS))
    return kova


def build(out):
    out.mkdir(parents=True)
    out = out.absolute()
    lld = build_windows.linker()
    for tool in ('clang', lld):
        subprocess.run([tool, '--version'], check=True)

    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        for dll in ('kernel32', 'absent'):  # Windows has no absent.dll
            (scratch / f'{dll}.def').write_text(f'LIBRARY "{dll}.dll"\nEXPORTS\n' + '\n'.join(KERNEL32.split()) + '\n')
            subprocess.run([lld, '/lib', '/machine:x64', f'/def:{scratch}/{dll}.def', f'/out:{scratch}/{dll}.lib'],
                           check=True)
        subprocess.run(['clang', '--no-default-config', '--target=x86_64-pc-windows-msvc', '-ffreestanding', '-O1',
                        '-Wall', '-Wextra', '-Werror', '-c', TOOLS / 'windows_fixtures.c', '-o', scratch / 'fixtures.obj'], check=True)
        kova = link_pairs(out, scratch)
        build_windows.link_suites(kova.built, kova.headers, out)
        for program in sorted({program for program, _, _ in RUNS.values()}):
            if not (out / f'{program}.exe').exists():
                entry = program if program not in ('bad_image', 'missing_dll') else 'ordinary'
                link(entry, out / f'{program}.exe', scratch / 'fixtures.obj',
                     scratch / ('absent.lib' if program == 'missing_dll' else 'kernel32.lib'))
    os.truncate(out / 'bad_image.exe', (out / 'bad_image.exe').stat().st_size // 2)
    (out / 'runs.json').write_text(json.dumps({name: [SECONDS if RUNS[name][0].rpartition('_')[0] not in SUITES else SUITE_SECONDS,
                                                      f'{program}.exe', *arguments]
                                               for name, (program, arguments, _) in RUNS.items()}, indent=1))
    shutil.copy(TOOLS / 'windows_run.py', out)
    return 0


def judge(results):
    rows = {}
    for line in results.read_text().splitlines():
        result = json.loads(line)
        name = result['name']
        wanted = RUNS[name][2]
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
    ratchet = target_cases.Ratchet(RUNS.keys() - FAILING.keys(), FAILING)
    problems, new, _ = target_cases.judge(LANE, rows, ratchet, RUNS.keys())
    problems += [f'FAIL {name}: passes, but {FAILING[name]}' for name in new]
    # A known failure that never ran shows nothing.
    problems += [f'FAIL {name}: no result' for name in FAILING.keys() - rows.keys()]
    print(target_cases.tally(LANE, rows, ratchet))
    print(''.join(line + '\n' for line in problems), end='')
    return int(bool(problems))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('command', choices=('build', 'judge'))
    parser.add_argument('path', type=Path)
    args = parser.parse_args()
    return {'build': build, 'judge': judge}[args.command](args.path)


if __name__ == '__main__':
    sys.exit(main())
