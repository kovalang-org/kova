#!/usr/bin/env python3
"""The Windows lane: programs built on Linux, run on a Windows x86-64 machine, judged on Linux.

  tools/windows_lane.py build DIR       the executables, and windows_run.py, which runs them there, in the new folder DIR
  tools/windows_lane.py judge RESULTS   judge what windows_run.py wrote

`gh workflow run tests.yml -f only=windows-x86_64` runs the three steps (tools/gate/README.md "Windows").

Most of the programs are the lane's own (windows_fixtures.c), which check that it reports each kind of end right. Two are
Kova's, one alone (windows_hello/) and one with C beside it (windows_program/), built in both modes and each run twice,
the second time into a panic. `kova` has no runtime for Windows yet, so a stand-in takes its place (windows_runtime/).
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
import dev_compiler
import target_cases  # also puts tools/gate on the path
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


# How each Kova program is linked, which is also in its executable's name.
LINKERS = ('lld', 'own')
# Each executable: its entry point, in windows_fixtures.c or for the Kova program in windows_runtime/entry.c, and what
# running it must show.
PROGRAMS = {
    'ordinary': ('ordinary', shown(3, b'to stdout\n', b'to stderr\n')),
    'exact_bytes': ('exact_bytes', shown(0xffffffff, bytes(range(256)), b'\xff\r\n\n\0')),
    'both_full': ('both_full', shown(0, b'o' * (1 << 20), b'e' * (1 << 20))),
    'crash': ('crash', shown(0xc0000005, b'before\n')),  # STATUS_ACCESS_VIOLATION
    'hang': ('hang', shown(1, b'waiting\n', notes=['stopped: time limit'])),
    'flood': ('flood', shown(1, b'x' * (1 << 20), notes=['stopped: output limit'])),
    'leaves_child': ('leaves_child', shown(0, b'started\n', notes=['left running: 1'])),
    'bad_image': ('ordinary', shown(None, notes=['not started: Windows error 193'])),  # ERROR_BAD_EXE_FORMAT
    'missing_dll': ('ordinary', shown(0xc0000135)),  # STATUS_DLL_NOT_FOUND
    **{f'{program}_{mode}_{linker}{suffix}': (entry, wanted)
       for program, printed, panic, trace in (('route', ROUTE, PANIC, TRACE), ('hello', b'hello, 42\n', HELLO_PANIC, HELLO_TRACE))
       for mode in ('development', 'release') for linker in LINKERS
       for suffix, entry, wanted in (
           ('', 'run', shown(0, printed)),
           ('_panic', 'run_with_an_argument', shown(FAILED, b'', panic + (trace if mode == 'development' else b''))))},
    **{f'archives_{linker}': ('kova_entry', shown(0, checks())) for linker in LINKERS},
    'wrong_expectation': ('ordinary', shown(3, b'to stdout', b'to stderr\n')),
}
FAILING = {'wrong_expectation': 'expects one line feed less than the program writes, to show that a difference fails'}

IMPORTS = {
    'kernel32': '''CreateProcessA ExitProcess GetCommandLineA GetCurrentProcess GetCurrentThreadStackLimits GetModuleFileNameA
        GetStdHandle RtlCaptureContext RtlLookupFunctionEntry RtlVirtualUnwind Sleep TerminateProcess WriteFile''',
    'ucrtbase': 'free malloc memcpy memmove realloc strlen',
}
IMPORTS['absent'] = IMPORTS['kernel32']  # Windows has no absent.dll


def compiler(scratch):
    """The command of `$KOVA`, or of this checkout's compiler, and its environment."""
    if named := os.environ.get('KOVA'):
        return Path(named).absolute(), dict(os.environ)
    # Built once and by the seed, it has no runtime or std of its own: an object needs none, and std's source is here.
    dev_compiler.provision()
    pin = seed_build.PUBLIC[workflow.host_target()].manifest
    subprocess.run([sys.executable, '-I', '-S', TOOLS / 'bootstrap/seed.py', 'run', seed_build.location(pin), pin, 'build',
                    '--no-cache', f'--out-dir={scratch}/compiler', 'cmd/kova'], cwd=TOOLS.parent, check=True)
    return scratch / 'compiler/kova', dict(os.environ, KOVA_SELFHOST_STD_SOURCE=str(TOOLS.parent / 'lib/std'))


class Kova:
    """The compiler, the Kova programs' objects and the archives they are linked with."""

    def __init__(self, scratch):
        self.scratch = scratch
        self.kova, self.env = compiler(scratch)
        self.headers = build_windows.unpack(scratch)
        self.cc = [*build_windows.cc(self.headers, build_windows.X64), '-O2', '-std=gnu11', '-Wall', '-Wextra', '-Werror']

    def compile(self, source, name, *flags):
        subprocess.run([*self.cc, *flags, '-c', source, '-o', self.scratch / name], check=True)
        return self.scratch / name

    def archive(self, name, *objects):
        build_windows.lld_link('/lib', '/nologo', f'/out:{self.scratch / name}', *objects, cwd=self.scratch)
        return self.scratch / name

    def build(self, program, mode, out, plan=None):
        """What `kova` writes for `program`: its object, or the executable its linker makes by the lines of `plan`."""
        package = {'route': TOOLS / 'windows_program', 'hello': TOOLS / 'windows_hello'}[program]
        env = dict(self.env, KOVA_INTERNAL_OBJECT=str(out))
        if plan:
            (self.scratch / 'plan').write_text(plan)
            env['KOVA_INTERNAL_RUNTIME'] = str(self.scratch / 'plan')
        subprocess.run([self.kova, 'build', '--target=windows-x86_64', f'--out-dir={self.scratch}/{mode}',
                        *(['--release'] if mode == 'release' else []), {'route': '.', 'hello': 'hello.kova'}[program]],
                       cwd=package, env=env, check=True)
        return out

    def runtime(self, mode):
        # `core/` holds much that the stand-in never calls, and some of that calls what it doesn't define.
        return self.compile(TOOLS / 'windows_runtime/entry.c', f'runtime_{mode}.obj', '-Wno-unused-function',
                            '-Wno-undefined-internal', '-I', TOOLS.parent / 'lib/runtime',
                            *(['-DKOVA_TRACE=1'] if mode == 'development' else []))


def plan(entry, archives, imports):
    """What `kova`'s linker is told where it has no runtime (`KOVA_INTERNAL_RUNTIME`, src/native_link.kova). `imports`
    are by DLL; the linker knows some of them itself."""
    return '\n'.join([f'entry {entry}', *(f'archive {a}' for a in archives),
                      *(f'import {dll} {" ".join(names.split())}' for dll, names in imports.items() if names)])


def link_kova(out, scratch, lld, libraries):
    """The Kova programs, each by lld-link and by Kova's linker."""
    kova = Kova(scratch)
    route = kova.compile(TOOLS / 'windows_program/route.c', 'route.obj')
    for mode in ('development', 'release'):
        runtime = kova.runtime(mode)
        archive = kova.archive(f'runtime_{mode}.a', runtime, route)
        for program in ('route', 'hello'):
            made = kova.build(program, mode, scratch / f'{program}_{mode}.obj')
            for suffix in ('', '_panic'):
                name = f'{program}_{mode}'
                entry = PROGRAMS[f'{name}_lld{suffix}'][0]
                lld(entry, out / f'{name}_lld{suffix}.exe', made, runtime, route, *libraries)
                kova.build(program, mode, out / f'{name}_own{suffix}.exe',
                           plan(entry, [archive], {f'{dll}.dll': IMPORTS[dll] for dll in ('kernel32', 'ucrtbase')}))
    link_archives(out, kova)


def link_archives(out, kova):
    """The program that calls into the archives of the heap and `std`'s C."""
    built = kova.scratch / 'built'
    built.mkdir()
    build_windows.build(built, kova.headers)
    image, _ = build_windows.link_check(built, kova.headers)
    (out / 'archives_lld.exe').write_bytes(image)
    check = kova.archive('check.a', kova.compile(TOOLS / 'windows_check.c', 'check.obj', '-DLINKER_GIVES_TLS'))
    archives = [check, *(built / build_windows.X64 / f'libkova-{a}.a' for a in ('std', 'heap'))]
    # Nothing of the Kova program is reached from this entry, so none of it is in the executable.
    kova.build('hello', 'release', out / 'archives_own.exe', plan('kova_entry', archives, build_windows.CHECK_IMPORTS))


def build(out):
    out.mkdir(parents=True)
    out = out.absolute()
    lld = build_windows.linker()
    for tool in ('clang', lld):
        subprocess.run([tool, '--version'], check=True)

    def link(entry, to, *inputs):
        subprocess.run([lld, '/nologo', '/nodefaultlib', '/subsystem:console', f'/entry:{entry}', f'/out:{to}', *inputs], check=True)

    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        for dll, names in IMPORTS.items():
            (scratch / f'{dll}.def').write_text(f'LIBRARY "{dll}.dll"\nEXPORTS\n' + '\n'.join(names.split()) + '\n')
            subprocess.run([lld, '/lib', '/machine:x64', f'/def:{scratch}/{dll}.def', f'/out:{scratch}/{dll}.lib'],
                           check=True)
        subprocess.run(['clang', '--no-default-config', '--target=x86_64-pc-windows-msvc', '-ffreestanding', '-O1',
                        '-Wall', '-Wextra', '-Werror', '-c', TOOLS / 'windows_fixtures.c', '-o', scratch / 'fixtures.obj'], check=True)
        link_kova(out, scratch, link, [scratch / 'kernel32.lib', scratch / 'ucrtbase.lib'])
        for name, (entry, _) in PROGRAMS.items():
            if not (out / f'{name}.exe').exists():
                link(entry, out / f'{name}.exe', scratch / 'fixtures.obj',
                     scratch / ('absent.lib' if name == 'missing_dll' else 'kernel32.lib'))
    os.truncate(out / 'bad_image.exe', (out / 'bad_image.exe').stat().st_size // 2)
    shutil.copy(TOOLS / 'windows_run.py', out)
    return 0


def judge(results):
    rows = {}
    for line in results.read_text().splitlines():
        result = json.loads(line)
        name = result['name']
        wanted = PROGRAMS[name][1]
        actual = shown(result['exit'], *(base64.b64decode(result[s], validate=True) for s in ('stdout', 'stderr')),
                       result['notes'])
        rows[name] = {'case': name, 'status': 'pass'}
        if not case_snapshot.matches(wanted, actual):
            rows[name]['status'] = 'fail'
            try:
                case_snapshot.compare(name, wanted, actual)
            except ValueError as difference:
                print(str(difference)[:2000])
    ratchet = target_cases.Ratchet(PROGRAMS.keys() - FAILING.keys(), FAILING)
    problems, new, _ = target_cases.judge(LANE, rows, ratchet, PROGRAMS.keys())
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
