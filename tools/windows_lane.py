#!/usr/bin/env python3
"""The Windows lane: programs built on Linux, run on a Windows x86-64 machine, judged on Linux.

  tools/windows_lane.py build DIR       the executables, and windows_run.py, which runs them there, in the new folder DIR
  tools/windows_lane.py judge RESULTS   judge what windows_run.py wrote

`gh workflow run tests.yml -f only=windows-x86_64` runs the three steps (tools/gate/README.md "Windows").

Most of the programs are the lane's own (windows_fixtures.c), which check that it reports each kind of end right. One is
Kova's with C beside it (windows_program/), built in both modes and each run twice, the second time into a panic. `kova`
links no Windows programs yet, and has no runtime for them: it writes the object, and lld-link links that with the C and
a stand-in for the runtime (windows_runtime/). Clang and lld-link build everything with no Windows SDK. `$KOVA` names the
compiler; without it the bootstrap seed builds this checkout's, in well under a minute.

Results are shown as a case's `expected.txt` shows a run and judged as the other target lanes are (target_cases.py), with
one program expected to fail.
"""

import argparse
import base64
import json
import os
from pathlib import Path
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
FAILED = 0xc0000409  # STATUS_STACK_BUFFER_OVERRUN, how Windows' C runtime ends a program that calls abort()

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
    'kova_development': ('run', shown(0, ROUTE)),
    'kova_development_panic': ('run_with_an_argument', shown(FAILED, b'', PANIC + TRACE)),
    'kova_release': ('run', shown(0, ROUTE)),
    'kova_release_panic': ('run_with_an_argument', shown(FAILED, b'', PANIC)),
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


def kova_objects(scratch):
    """The objects to link for the Kova program, by mode."""
    kova, env = compiler(scratch)
    cc = [*build_windows.cc(build_windows.unpack(scratch), build_windows.X64), '-O2', '-std=gnu11', '-Wall', '-Wextra', '-Werror']
    package = TOOLS / 'windows_program'
    subprocess.run([*cc, '-c', package / 'route.c', '-o', scratch / 'route.obj'], check=True)
    objects = {}
    for mode, flags, traced in (('development', [], ['-DKOVA_TRACE=1']), ('release', ['--release'], [])):
        program, runtime = scratch / f'kova_{mode}.obj', scratch / f'runtime_{mode}.obj'
        subprocess.run([kova, 'build', '--target=windows-x86_64', f'--out-dir={scratch}/{mode}', *flags, '.'], cwd=package,
                       env=dict(env, KOVA_INTERNAL_OBJECT=str(program)), check=True)
        # `core/` holds much that the stand-in never calls, and some of that calls what it doesn't define.
        subprocess.run([*cc, *traced, '-Wno-unused-function', '-Wno-undefined-internal', '-I', TOOLS.parent / 'lib/runtime',
                        '-c', TOOLS / 'windows_runtime/entry.c', '-o', runtime], check=True)
        objects[mode] = [program, scratch / 'route.obj', runtime]
    return objects


def build(out):
    out.mkdir(parents=True)
    lld = subprocess.run(['clang', '-print-prog-name=lld-link'], check=True, capture_output=True, text=True).stdout.strip()
    for tool in ('clang', lld):
        subprocess.run([tool, '--version'], check=True)
    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        for dll, names in IMPORTS.items():
            (scratch / f'{dll}.def').write_text(f'LIBRARY "{dll}.dll"\nEXPORTS\n' + '\n'.join(names.split()) + '\n')
            subprocess.run([lld, '/lib', '/machine:x64', f'/def:{scratch}/{dll}.def', f'/out:{scratch}/{dll}.lib'],
                           check=True)
        subprocess.run(['clang', '--no-default-config', '--target=x86_64-pc-windows-msvc', '-ffreestanding', '-O1',
                        '-Wall', '-Wextra', '-Werror', '-c', TOOLS / 'windows_fixtures.c', '-o', scratch / 'fixtures.obj'], check=True)
        objects = kova_objects(scratch)
        for name, (entry, _) in PROGRAMS.items():
            if name.startswith('kova_'):
                inputs = [*objects[name.split('_')[1]], scratch / 'kernel32.lib', scratch / 'ucrtbase.lib']
            else:
                inputs = [scratch / 'fixtures.obj', scratch / ('absent.lib' if name == 'missing_dll' else 'kernel32.lib')]
            subprocess.run([lld, '/nologo', '/nodefaultlib', '/subsystem:console', f'/entry:{entry}',
                            f'/out:{out / name}.exe', *inputs], check=True)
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
