#!/usr/bin/env python3
"""The Windows lane: programs built on Linux, run on a Windows x86-64 machine, judged on Linux.

  tools/windows_lane.py build DIR       the executables, and windows_run.py, which runs them there, in the new folder DIR
  tools/windows_lane.py judge RESULTS   judge what windows_run.py wrote

`gh workflow run tests.yml -f only=windows-x86_64` runs the three steps (tools/gate/README.md "Windows").

The programs are the lane's own (windows_fixtures.c), which check that it reports each kind of end right; `kova` makes
no Windows programs yet. Clang and lld-link build them with no Windows SDK. Results are shown as a case's `expected.txt`
shows a run and judged as the other target lanes are (target_cases.py), with one program expected to fail.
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

import target_cases  # also puts tools/gate on the path
import case_snapshot
from case_program import streams

LANE = 'windows-x86_64'
TOOLS = Path(__file__).resolve().parent


def shown(code, stdout=b'', stderr=b'', notes=()):
    """A run as `expected.txt` shows one, then a line for each note of windows_run.py's: all there is of a program that
    didn't start, whose `code` is None."""
    # No program here is given a temporary directory whose name could show.
    ran = b'' if code is None else streams((code, stdout, stderr), {'TMPDIR': '$TMPDIR'})
    return ran + ''.join(note + '\n' for note in notes).encode()


# Each executable: its entry point in windows_fixtures.c, and what running it must show.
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
    'wrong_expectation': ('ordinary', shown(3, b'to stdout', b'to stderr\n')),
}
FAILING = {'wrong_expectation': 'expects one line feed less than the program writes, to show that a difference fails'}

KERNEL32 = ('CreateProcessA', 'ExitProcess', 'GetCommandLineA', 'GetModuleFileNameA', 'GetStdHandle', 'Sleep', 'WriteFile')


def build(out):
    out.mkdir(parents=True)
    lld = subprocess.run(['clang', '-print-prog-name=lld-link'], check=True, capture_output=True, text=True).stdout.strip()
    for tool in ('clang', lld):
        subprocess.run([tool, '--version'], check=True)
    with tempfile.TemporaryDirectory() as scratch:
        scratch = Path(scratch)
        for dll in ('kernel32', 'absent'):  # Windows has no absent.dll
            (scratch / f'{dll}.def').write_text(f'LIBRARY "{dll}.dll"\nEXPORTS\n' + '\n'.join(KERNEL32) + '\n')
            subprocess.run([lld, '/lib', '/machine:x64', f'/def:{scratch}/{dll}.def', f'/out:{scratch}/{dll}.lib'],
                           check=True)
        subprocess.run(['clang', '--no-default-config', '--target=x86_64-pc-windows-msvc', '-ffreestanding', '-O1',
                        '-Wall', '-Wextra', '-Werror', '-c', TOOLS / 'windows_fixtures.c', '-o', scratch / 'fixtures.obj'], check=True)
        for name, (entry, _) in PROGRAMS.items():
            dll = 'absent' if name == 'missing_dll' else 'kernel32'
            subprocess.run([lld, '/nologo', '/nodefaultlib', '/subsystem:console', f'/entry:{entry}',
                            f'/out:{out / name}.exe', scratch / 'fixtures.obj', scratch / f'{dll}.lib'], check=True)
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
