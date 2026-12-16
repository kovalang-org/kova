#!/usr/bin/env python3
"""Plant fork, exec, thread, capture and coordinator-exit workloads in the real watchdog."""

import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
from tempfile import TemporaryDirectory
import time


WATCH = '--internal-case-watch'


def eventually(condition, timeout=10):
    deadline = time.monotonic() + timeout
    while not condition():
        if time.monotonic() >= deadline:
            raise AssertionError('condition did not become true')
        time.sleep(.02)


def probe(runner, kova, d, root, limit_tests):
    binary = d / 'fixture'
    fixture = Path(__file__).with_name('case_containment.c')
    for name, flags in ((binary, []), (d / 'asan', ['-fsanitize=address,undefined']),
                        (d / 'tsan', ['-fsanitize=thread'])):
        subprocess.run(['clang', '-O2', '-Wall', '-Wextra', '-Werror', '-pthread', *flags,
                        fixture, '-o', name], check=True)

    def paths(label):
        return root / f'{d.name}-{label}', d / f'{label}.json', d / f'{label}.pid'

    def watched(label, tool, mode, minimum, limit=None, timeout=30, killed=False):
        leaf, meter, pid = paths(label)
        result = subprocess.run([runner, WATCH, leaf, meter, str(os.getpid()), tool, mode, pid],
                                capture_output=True, timeout=timeout)
        assert result.returncode == 0, result.stderr.decode()
        row = json.loads(meter.read_text())
        assert row['limit'] == limit, row
        assert row['cpu_us'] >= minimum, row
        assert row['term'] == ({'signal': 'KILL'} if limit or killed else {'exited': 0}), (row, result.stderr)
        assert not leaf.exists(), leaf
        if pid.exists():
            assert not (Path('/proc') / pid.read_text().strip()).exists(), pid.read_text()
        print(f'{label}: {row["cpu_us"] / 1e6:.6f} CPU s, {row["wall_us"] / 1e6:.3f} wall s', flush=True)

    def killed_coordinator():
        leaf, meter, pid = paths('killed-coordinator')
        command = [runner, WATCH, leaf, meter]
        # A separate parent lets the harness kill just the coordinator, not the
        # watchdog. The detached grandchild still has capture descriptors open.
        proc = subprocess.Popen(['python3', '-c', '''
import os, subprocess, sys
argv = sys.argv[1:]
subprocess.Popen([*argv[:4], str(os.getpid()), *argv[4:]], stderr=subprocess.DEVNULL).wait()
''', *command, binary, 'hold', pid])
        try:
            eventually(lambda: pid.exists() and pid.stat().st_size > 0)
        finally:
            proc.send_signal(signal.SIGKILL)
            proc.wait(timeout=10)
        eventually(lambda: not leaf.exists())
        eventually(lambda: not (Path('/proc') / pid.read_text().strip()).exists())
        assert not meter.exists(), meter
        print('SIGKILL of coordinator: detached child reaped, cgroup removed', flush=True)

    def worker_hangs():
        # Neither pause is in an action: one is in prerequisite setup, the
        # other is in the snapshot comparison after the default test succeeds.
        staged = d / 'staged'
        setup = staged / 'hang_setup'
        compare = staged / 'hang_comparison'
        tty = staged / 'hang_tty'
        tsan = staged / 'hang_tsan'
        cases = (setup, compare, tty, tsan)
        for case in cases:
            case.mkdir(parents=True)
            (case / 'expected.txt').touch()
            (case / 'main.test.kova').write_text('test "ok" {}\n')
        os.mkfifo(setup / 'needs.txt')
        os.mkfifo(compare / 'expected-doc.txt')
        (tty / 'runs.txt').write_text('hang_tty & tty input.txt\n')
        (tty / 'input.txt').touch()
        (tsan / 'tests.txt').write_text('--sanitize=thread\n')
        tty_pid, tsan_pid = d / 'tty.pid', d / 'tsan.pid'
        wrap = d / 'kova-with-hangs'
        wrap.write_text(f'''#!/bin/sh
if [ "$1" = run ]; then exec {shlex.join([str(binary), 'hold', str(tty_pid)])}; fi
if [ "$1" = test ]; then
    for arg do
        if [ "$arg" = --sanitize=thread ]; then exec {shlex.join([str(binary), 'hold', str(tsan_pid)])}; fi
    done
fi
exec {shlex.quote(str(kova))} "$@"
''')
        wrap.chmod(0o700)
        before = set(root.glob('kova-cases-*'))
        result = subprocess.run([runner, wrap, staged, '--jobs=4'], capture_output=True,
                                text=True, timeout=360, env={**os.environ, 'TMPDIR': str(d)})
        leaked = set(root.glob('kova-cases-*')) - before
        assert not leaked, leaked
        assert result.returncode == 1, result
        reports = dict(re.findall(r'^FAIL (\w+): wall \(hang watchdog\) limit[^\n]*\n(.*?)(?=\n\n)',
                                  result.stdout, re.M | re.S))
        assert reports.keys() == {case.name for case in cases}, result.stdout
        for case in (setup, compare):
            assert 'active action: none recorded' in reports[case.name], reports[case.name]
        for case, pid_file, action in ((tty, tty_pid, 'run (ordinary): hang_tty & tty input.txt'),
                                       (tsan, tsan_pid, 'test_variant (ordinary): --sanitize=thread')):
            report = reports[case.name]
            assert f'active action: {action}\n' in report, report
            pid = pid_file.read_text().strip()
            threads = re.search(rf'^  pid {pid}:\n((?:    tid [^\n]+\n?)+)', report, re.M)
            assert threads and threads[1].count('state S, wchan: ') == 2, report
            assert not (Path('/proc') / pid).exists(), pid
        print(result.stdout, end='', flush=True)

    with ThreadPoolExecutor(3) as pool:
        long = []
        if limit_tests:
            long = [pool.submit(worker_hangs),
                    pool.submit(watched, 'cpu-limit', binary, 'cpu-limit', 1, 'cpu', 240)]
        watched('worker', binary, 'worker', 145_000)
        watched('auto-reap', binary, 'auto-reap', 145_000)
        watched('re-exec', binary, 're-exec', 290_000)
        watched('detached-capture', binary, 'detached', 145_000)
        watched('worker-killed', binary, 'crash', 145_000, killed=True)
        watched('asan-threads', d / 'asan', 'threads', 580_000)
        watched('tsan-threads', d / 'tsan', 'threads', 580_000)
        killed_coordinator()
        for task in long:
            task.result()


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('runner', type=Path)
    p.add_argument('kova', type=Path)
    p.add_argument('--limits', action='store_true', help='also exercise both production limits (takes five minutes)')
    args = p.parse_args()
    runner = args.runner.resolve(strict=True)
    kova = args.kova.resolve(strict=True)
    # An inherited SIG_IGN auto-reaps children unless the supervisor resets it.
    subprocess.run(['sh', '-c', 'trap "" CHLD; exec "$@"', 'sh', runner, '--check-cgroups'], check=True)
    path = next(line[4:] for line in Path('/proc/self/cgroup').read_text().splitlines() if line.startswith('0::/'))
    with TemporaryDirectory(prefix='kova-containment-', dir='/var/tmp') as d:
        probe(runner, kova, Path(d), Path('/sys/fs/cgroup') / path, args.limits)


if __name__ == '__main__':
    main()
