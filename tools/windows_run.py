#!/usr/bin/env python3
"""The Windows lane's side on Windows: run each program of a folder and write what it did, for Linux to judge.

  python windows_run.py PROGRAMS RESULTS

PROGRAMS holds the executables and `runs.json`: how many run at once, and each run by its name, with the `seconds` it
has, its `program` there and `arguments`, and if it needs them the `name` it is started by, the variables of its
`environment` beside this script's own, the `folder` of PROGRAMS/folders that a copy named `started_in` is made of, for
it to start in, with a `$TMPDIR` beside it, whose path is `$TMPDIR` in what is written, its `case`, `stdin`, the bytes
of standard input, and `note`, for a test that is to panic: its third argument is then a file the runtime writes the
panic's message to. RESULTS gets a line of JSON for each as it ends: `name`, `exit` (all 32 bits, unsigned; null if
Windows refused to start it), `stdout`, `stderr` and `note` (their exact bytes, in base64) and `notes`, what else a
judge must know: Windows' error for a refusal, the case whose program Defender took for malware, a stop at the time or
output limit, or processes left running.
It judges nothing, and needs only Python.

Each program starts suspended and is put in a job object of its own before it runs, so that every process it starts is
in the job too. The job is ended after the program, and Windows ends it when this script dies, however it dies.
"""

import base64
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
import ctypes
from ctypes import wintypes
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import threading
import time

OUTPUT_BYTES = 1 << 20  # of each stream
KILLED = 1  # the exit code of a program this script stops

CREATE_SUSPENDED = 0x4
SEM_FAILCRITICALERRORS, SEM_NOGPFAULTERRORBOX = 0x1, 0x2
JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE = 0x2000
JobObjectBasicProcessIdList, JobObjectExtendedLimitInformation = 3, 9


def function(library, name, result, *arguments):
    found = getattr(ctypes.WinDLL(library, use_last_error=True), name)
    found.restype, found.argtypes = result, arguments
    return found


def check(result):
    if not result:
        raise ctypes.WinError(ctypes.get_last_error())
    return result


class Job:
    """A job object whose processes all end with it."""

    def __init__(self):
        HANDLE, BOOL, DWORD, POINTER = wintypes.HANDLE, wintypes.BOOL, wintypes.DWORD, ctypes.c_void_p
        self.assign = function('kernel32', 'AssignProcessToJobObject', BOOL, HANDLE, HANDLE)
        self.query = function('kernel32', 'QueryInformationJobObject', BOOL, HANDLE, ctypes.c_int, POINTER, DWORD, POINTER)
        self.terminate = function('kernel32', 'TerminateJobObject', BOOL, HANDLE, wintypes.UINT)
        self.handle = check(function('kernel32', 'CreateJobObjectW', HANDLE, POINTER, wintypes.LPCWSTR)(None, None))
        # JOBOBJECT_EXTENDED_LIMIT_INFORMATION, 144 bytes on 64-bit Windows; LimitFlags is at byte 16.
        limits = (DWORD * 36)()
        limits[4] = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
        check(function('kernel32', 'SetInformationJobObject', BOOL, HANDLE, ctypes.c_int, POINTER, DWORD)(
            self.handle, JobObjectExtendedLimitInformation, limits, ctypes.sizeof(limits)))

    def add(self, process):
        check(self.assign(self.handle, process))

    def others(self, pid):
        """How many of its processes run beside `pid`, which may just have ended."""
        # JOBOBJECT_BASIC_PROCESS_ID_LIST: two 32-bit counts, then the IDs, each as wide as a pointer.
        ids = (ctypes.c_size_t * 1025)()
        check(self.query(self.handle, JobObjectBasicProcessIdList, ids, ctypes.sizeof(ids), None))
        return sum(other != pid for other in ids[1:1 + (ids[0] >> 32)])

    def end(self):
        check(self.terminate(self.handle, KILLED))

    def close(self):
        check(function('kernel32', 'CloseHandle', wintypes.BOOL, wintypes.HANDLE)(self.handle))


def run(program, command, seconds, environment, folder, stdin, case):
    with closing(Job()) as job:  # an error here ends the program too, and with it the readers
        streams, over = (bytearray(), bytearray()), threading.Event()

        def read(pipe, kept):
            while block := pipe.read(65536):
                kept += block
                if len(kept) > OUTPUT_BYTES:
                    del kept[OUTPUT_BYTES:]
                    over.set()
                    job.end()

        try:
            child = subprocess.Popen(command, executable=program, cwd=folder, env=environment, stdin=stdin or subprocess.DEVNULL, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, bufsize=0, creationflags=CREATE_SUSPENDED)
        except OSError as refused:  # a bad image, or a policy against it; a missing DLL is an exit code
            if refused.winerror == 225:  # ERROR_VIRUS_INFECTED; a missing file alone is not evidence
                return None, *streams, [f'taken by Defender: {case}']
            return None, *streams, [f'not started: Windows error {refused.winerror}']
        process = int(child._handle)
        try:
            job.add(process)
        except OSError:
            child.kill()
            raise
        readers = [threading.Thread(target=read, args=args) for args in zip((child.stdout, child.stderr), streams)]
        for reader in readers:
            reader.start()
        # Popen closes the thread's handle, which ResumeThread takes; this takes the process's.
        if failed := function('ntdll', 'NtResumeProcess', ctypes.c_long, wintypes.HANDLE)(process):
            raise OSError(f'NtResumeProcess: 0x{failed & 0xffffffff:08x}')
        notes = []
        try:
            child.wait(seconds)
            if left := job.others(child.pid):
                notes = [f'left running: {left}']
        except subprocess.TimeoutExpired:
            notes = ['stopped: time limit']
        # The pipes end only once every process that holds them has: a child left running would keep them open.
        job.end()
        for reader in readers:
            reader.join()
        if over.is_set():
            notes = ['stopped: output limit']
        return child.wait(), *streams, notes


def main(programs, results):
    print(f'{platform.platform()} {platform.machine()}; image {os.environ.get("ImageOS")} '
          f'{os.environ.get("ImageVersion")}; Python {sys.version}', flush=True)
    # The programs inherit this: a crash ends one at once, with no dialog and no error report.
    function('kernel32', 'SetErrorMode', wintypes.UINT, wintypes.UINT)(SEM_FAILCRITICALERRORS | SEM_NOGPFAULTERRORBOX)
    folder = Path(programs).resolve()
    Path(results).parent.mkdir(exist_ok=True)
    plan = json.loads((folder / 'runs.json').read_text(encoding='utf-8'))

    def one(item, scratch):
        name, wanted = item
        started = time.monotonic()
        arguments, note = list(wanted['arguments']), None
        if wanted.get('note'):
            note = Path(scratch) / f'{name}.note'
            arguments[2] = str(note)
        program, start, environment = folder / wanted['program'], Path(scratch), wanted.get('environment', {})
        if 'folder' in wanted:
            own = start / name[:16]  # short, for the paths in it
            start, temporary = own / wanted['started_in'], (own / 'tmp').as_posix()
            shutil.copytree(folder / 'folders' / wanted['folder'], start)
            os.mkdir(temporary)
            arguments = [a.replace('$TMPDIR', temporary) for a in arguments]
            environment = {k: v.replace('$TMPDIR', temporary) for k, v in environment.items()} | {'TMPDIR': temporary}
        stdin = None
        if wanted.get('stdin') is not None:
            stdin = tempfile.TemporaryFile()
            stdin.write(base64.b64decode(wanted['stdin']))
            stdin.seek(0)
        code, stdout, stderr, notes = run(program, [wanted.get('name', str(program)), *arguments], wanted['seconds'],
                                          os.environ | environment, start, stdin, wanted.get('case', name))
        panic = note.read_bytes() if note and note.exists() else None
        if 'folder' in wanted:
            stdout, stderr = (text.replace(temporary.encode(), b'$TMPDIR') for text in (stdout, stderr))
            panic = panic and panic.replace(temporary.encode(), b'$TMPDIR')
            shutil.rmtree(own, ignore_errors=True)
        return time.monotonic() - started, dict(name=name, case=wanted.get('case', name), program=wanted['program'],
                                                count=len(plan['runs']), exit=code, stdout=base64.b64encode(stdout).decode(),
                                                stderr=base64.b64encode(stderr).decode(), note=None if panic is None else base64.b64encode(panic).decode(), notes=notes)

    # Those with no folder start in an empty one.
    with (open(results, 'w', encoding='utf-8', newline='\n') as out, tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as scratch,
          ThreadPoolExecutor(plan['at_once'] or os.cpu_count()) as pool):
        for took, result in pool.map(lambda item: one(item, os.path.realpath(scratch)), plan['runs'].items()):
            if plan['at_once'] == 1 or result['notes']:
                ended = 'no exit' if result['exit'] is None else f'exit 0x{result["exit"]:08x}'
                print(f'{result["case"]} {result["name"]}: {ended}, {took:.2f} s {"; ".join(result["notes"])}', flush=True)
            out.write(json.dumps(result) + '\n')
            out.flush()
        print(f'{len(plan["runs"])} runs', flush=True)


if __name__ == '__main__':
    main(*sys.argv[1:])
