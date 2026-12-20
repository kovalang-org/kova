#!/usr/bin/env python3
"""Exercise Linux case accounting, timeouts and cleanup. Use --limits for production budgets."""

import argparse
import ctypes
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

import case_program
import case_watch
import run_cases


CHARGES = {'worker': 145_000, 'auto-reap': 145_000, 're-exec': 290_000, 'asan': 580_000, 'tsan': 580_000}
HANGS = {'setup': 'setup', 'comparison': 'doc: comparison', 'tty': 'run: tty & tty input.txt',
         'tsan_test': 'test_variant: --sanitize=thread', 'stdin': 'setup'}


def compile_fixtures(d):
    fixture = Path(__file__).with_name('case_containment.c')
    for name, flags in (('fixture', []), ('asan', ['-fsanitize=address,undefined']), ('tsan', ['-fsanitize=thread'])):
        subprocess.run(['clang', '-O2', '-Wall', '-Wextra', '-Werror', '-pthread', *flags,
                        fixture, '-o', d / name], check=True)


def stage(d):
    compile_fixtures(d)
    for name in HANGS:
        case = d / name
        case.mkdir()
        (case / 'expected.txt').touch()
        (case / 'main.test.kova').write_text('test "ok" {}\n')
    os.mkfifo(d / 'setup/needs.txt')
    os.mkfifo(d / 'comparison/expected-doc.txt')
    (d / 'tty/runs.txt').write_text('tty & tty input.txt\n')
    (d / 'tty/input.txt').touch()
    (d / 'tsan_test/tests.txt').write_text('--sanitize=thread\n')
    # Exercise the real action dispatcher without requiring a compiler or its caches.
    tool = d / 'tool'
    tool.write_text(f'''#!/bin/sh
case "$*" in
    run*|test*--sanitize=thread*) exec {shlex.quote(str(d / 'fixture'))} hold "$PWD.pid" ;;
    test*) echo '1 test: 1 passed, 0 failed' ;;
    doc*) : ;;
    *) exit 1 ;;
esac
''')
    tool.chmod(0o700)


def workload(case, work):
    d, name = case.parent, case.name
    (d / f'{name}.worker').write_text(str(os.getpid()))
    if name == 'stdin':
        read, write = os.pipe()
        case_program.command(['cat'], d, os.environ, stdin=read)  # writer stays open
    elif name in HANGS:
        return run_cases.execute(d / 'tool', case, work, d, 'ordinary')
    elif name == 'malformed':
        return name
    elif name == 'killed':
        os.kill(os.getpid(), signal.SIGKILL)
    elif name == 'missing':
        os._exit(0)  # no result file
    elif name == 'spawn':
        case_program.command([d / 'absent'], d, os.environ)
    else:
        tool, mode = (name, 'threads') if name in ('asan', 'tsan') else ('fixture', name)
        code, out, err = case_program.command([d / tool, mode, d / f'{name}.pid'], d, os.environ)
        if code != (-signal.SIGKILL if name == 'crash' else 0):
            raise RuntimeError(f'{name}: {code}, {out!r}, {err!r}')
        if name in ('detached', 'crash'):
            (d / f'{name}.exit').write_text(str(code))
        return name
    raise RuntimeError(f'{name} unexpectedly completed')


def coordinate(d, names, limits):
    # Keep shortened budgets local to this process. Inherit ignored SIGCHLD as
    # a shell with `trap "" CHLD` would; the runner must still reap its workers.
    (case_watch.group_root() / d.name / 'cgroup.procs').write_text(str(os.getpid()))
    signal.signal(signal.SIGCHLD, signal.SIG_IGN)
    if not limits:
        if 'cpu-limit' in names:
            case_watch.CPU_US = 400_000
        if 'setup' in names:
            case_watch.WALL_US = 3_000_000
    if 'malformed' in names:
        # Corrupt one successful watchdog's meter before it crosses the process
        # boundary. The coordinator must reject just that slot, even on exit 0.
        watch = case_watch.watch

        def corrupt_meter(*args):
            value, cost = watch(*args)
            if value == 'malformed':
                cost['cpu_us'] = True
            return value, cost

        case_watch.watch = corrupt_meter
    cases = [d / name for name in names]
    rows = list(case_watch.guarded(len(cases), cases, workload))
    if [case for case, _ in rows] != cases:
        raise AssertionError(f'missing or reordered results: {rows}')
    for case, result in rows:
        if case.name in CHARGES:
            if result is None:
                raise AssertionError(f'{case.name}: missing watchdog result')
            value, cost = result
            if value != case.name or cost['cpu_us'] < CHARGES[case.name] or cost['wall_us'] <= 0:
                raise AssertionError((case, result))
            print(case.name, cost, flush=True)
        elif result is not None:
            raise AssertionError(f'{case.name} passed: {result}')


def eventually(condition):
    deadline = time.monotonic() + 10
    while not condition():
        if time.monotonic() >= deadline:
            raise AssertionError('condition did not become true')
        time.sleep(.02)


def exercise(d, names, limits=False):
    # Give the coordinator its own subtree so an independent outer timeout
    # can clean up even a broken drain, without touching concurrent suites.
    root = case_watch.group_root() / d.name
    root.mkdir()
    try:
        with (d / 'log').open('w+') as log:
            command = [sys.executable, '-B', __file__, '--coordinate', d, *names]
            if limits:
                command.append('--limits')
            with subprocess.Popen(command, stderr=log, env={**os.environ, 'TMPDIR': str(d)}) as proc:
                try:
                    if 'hold' in names:
                        pid = d / 'hold.pid'
                        eventually(lambda: pid.exists() and pid.stat().st_size)
                        proc.kill()
                    status = proc.wait(timeout=360 if limits else 30)
                finally:
                    if proc.poll() is None:
                        proc.kill()
            if 'hold' in names:
                # The subreaper adopts the orphaned watchdog. It must exit
                # after draining, not just leave an empty group for us to remove.
                eventually(lambda: os.waitpid(-1, os.WNOHANG)[0])
            log.seek(0)
            report = log.read()
        if status != (-signal.SIGKILL if 'hold' in names else 0):
            raise AssertionError((status, report))
        if any(root.glob('kova-cases-*')) or case_watch.field(root / 'cgroup.events', 'populated'):
            raise AssertionError(f'leftover case in {root}: {report}')
        for name in names:
            files = [d / f'{name}.worker']
            if name in ('detached', 'crash', 'hold', 'tty', 'tsan_test'):
                files.append(d / f'{name}.pid')
            for path in files:
                pid = int(path.read_text())
                if Path('/proc', str(pid)).exists():
                    raise AssertionError(f'{name}: surviving pid {pid}')
        return report
    finally:
        if case_watch.field(root / 'cgroup.events', 'populated'):
            (root / 'cgroup.kill').write_text('1')
            eventually(lambda: not case_watch.field(root / 'cgroup.events', 'populated'))
        # Reap anything adopted during emergency cleanup, too.
        try:
            while True:
                os.wait()
        except ChildProcessError:
            pass
        for leaf in root.glob('kova-cases-*'):
            leaf.rmdir()
        root.rmdir()


def probe(limits=False):
    if ctypes.CDLL(None).prctl(36, 1, 0, 0, 0):  # PR_SET_CHILD_SUBREAPER
        raise RuntimeError('cannot adopt orphan watchdog')
    with TemporaryDirectory(prefix='kova-containment-') as tmp:
        d = Path(tmp)
        stage(d)
        report = exercise(d, ['malformed', *CHARGES, 'detached', 'crash', 'spawn', 'killed', 'missing'])
        for name, status in (('detached', 0), ('crash', -signal.SIGKILL)):
            match = re.search(rf'^FAIL {name}: surviving descendant: [^;]*; cpu_us: (\d+);', report, re.M)
            if not match or int(match[1]) < 145_000 or int((d / f'{name}.exit').read_text()) != status:
                raise AssertionError(report)
        if not all(text in report for text in ('FAIL spawn: worker status 256;', 'FAIL killed: worker status 9;',
                                                'FAIL missing: [Errno 2]', 'FAIL malformed: invalid watchdog result')):
            raise AssertionError(report)
        if 'case coordinator exited' not in exercise(d, ['hold']):
            raise AssertionError('watchdog missed coordinator death')
        report = exercise(d, [*HANGS, 'cpu-limit'], limits)
        if 'FAIL cpu-limit: CPU limit' not in report:
            raise AssertionError(report)
        for name, action in HANGS.items():
            match = re.search(rf'^FAIL {name}: wall limit [^\n]*thread wait sites before kill:\n'
                              r'([^;]+); cpu_us: \d+; active action: (.*)$', report, re.M)
            if not match or match[2] != action:
                raise AssertionError(report)
            if name in ('tty', 'tsan_test'):
                pid = (d / f'{name}.pid').read_text().strip()
                if len(re.findall(rf'^{pid}/\d+: state S, wchan: .+', match[1], re.M)) != 2:
                    raise AssertionError(report)
        print(report.replace('FAIL ', 'Expected failure: '), end='', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--limits', action='store_true')
    parser.add_argument('--coordinate', nargs='+')
    args = parser.parse_args()
    if args.coordinate:
        coordinate(Path(args.coordinate[0]), args.coordinate[1:], args.limits)
    else:
        probe(args.limits)
