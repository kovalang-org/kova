"""Exercise the Python case watchdog on macOS. --limits spends the full production budgets."""

from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import json
import os
from pathlib import Path
import plistlib
import re
import shlex
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
import time

import case_cache
import case_coalition as kernel
import case_darwin
import case_watch
import check_cases
from check_containment import compile_fixtures, eventually


def coordinate(root, limits):
    # Keep the probe's compiler caches private, even if another run warmed them.
    case_cache.generation = lambda fallback: fallback
    if not limits and root.name != 'reaped-abort':
        case_watch.WALL_US = 5_000_000
        if root.name == 'fanout':
            case_watch.CPU_US = 2_000_000
    if root.name == 'denied':
        # Deny the admission signal in the real supervisor before it releases the worker.
        script = case_darwin.PYTHON[-1]
        case_darwin.PYTHON[-1:] = ['-c', f'''import runpy, sys, time
sys.path.insert(0, {str(Path(script).parent)!r})
import case_coalition
case_coalition.can_signal = lambda group, pid: time.sleep(.25) or False
runpy.run_path({script!r}, run_name='__main__')''']
        sys.argv[1:] = ['--check-coalitions']
    else:
        sys.argv[1:] = [str(root / 'kova'), str(root / 'cases'), '--mode=ordinary', '--report', str(root / 'report')]
    sys.exit(check_cases.main())


def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


@contextmanager
def coordinator(root, limits):
    env = dict(os.environ, TMPDIR=str(root))
    with subprocess.Popen([sys.executable, '-B', __file__, 'coordinate', root, str(int(limits))],
                          env=env, start_new_session=True, text=True, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as proc:
        try:
            yield proc
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.communicate(timeout=45)  # the supervisor still has the log pipe


def probe(base, label, limits, *, reason=None, action=None, minimum=0):
    root = base / 'runs' / label
    case = root / 'cases' / label
    case.mkdir(parents=True)
    (case / 'main.kova').touch()
    (case / 'expected.txt').write_text('1 test: 1 passed, 0 failed\nexit: 0\n')
    pidfile = root / 'pid'
    tool, mode, command = 'fixture', label, 'test'
    if label == 'setup':
        os.mkfifo(case / 'needs.txt')
    elif label == 'comparison':
        os.mkfifo(case / 'expected-doc.txt')
        command = 'none'
    elif label == 'terminal':
        (case / 'runs.txt').write_text('main & tty input.txt\n')
        (case / 'input.txt').touch()
        mode, command = 'hold', 'run'
    elif label == 'warmup':
        (case / 'tests.txt').write_text('--sanitize=thread\n')
        mode, command = 'hold', 'build'
    elif label in ('coordinator', 'supervisor'):
        mode = 'hold'
    elif label in ('asan', 'tsan'):
        tool, mode = label, 'threads'
    wrapper = root / 'kova'
    wrapper.write_text(f'''#!/bin/sh
if [ "$1" = test ]; then echo '1 test: 1 passed, 0 failed'; fi
if [ "$1" = {command} ]; then
    if [ "$1" = run ]; then test -t 0 && test -t 1 || exit 2; fi
    exec {shlex.join([str(base / tool), mode, str(pidfile)])}
fi
''')
    wrapper.chmod(0o700)
    start = time.monotonic()
    with coordinator(root, limits) as proc:
        # Observe from outside both watchdogs. Save the job identity *before* teardown.
        eventually(lambda: any(root.glob('kova-job-*/pids')) or proc.poll() is not None)
        if proc.poll() is not None:
            raise AssertionError(proc.communicate()[0])
        job, = root.glob('kova-job-*')
        service = case_darwin.DOMAIN + '/' + plistlib.loads((job / 'job.plist').read_bytes())['Label']
        leader, worker = json.loads((job / 'pids').read_text())
        group = kernel.coalition(leader)
        assert group and kernel.coalition(worker) == group != kernel.coalition(os.getpid())
        if label in ('coordinator', 'supervisor'):
            eventually(lambda: pidfile.exists() and pidfile.stat().st_size)
            if label == 'coordinator':
                os.killpg(proc.pid, signal.SIGKILL)
            else:
                watcher = int(subprocess.check_output(['pgrep', '-P', str(proc.pid)]))
                os.kill(watcher, signal.SIGKILL)
        log = proc.communicate(timeout=380 if limits else 75)[0]
    elapsed = time.monotonic() - start
    if mode in ('hold', 'detached'):
        child = int(pidfile.read_text())
        eventually(lambda: gone(child))
    eventually(lambda: not job.exists() and gone(leader) and gone(worker))
    assert subprocess.run(['launchctl', 'print', service], capture_output=True).returncode == 113, service
    assert not kernel.members(group), group
    try:
        assert kernel.usage(group)[0] == 0, group
    except ProcessLookupError:
        pass
    assert proc.returncode == (-9 if label == 'coordinator' else int(reason is not None)), (label, log)
    if reason:
        assert reason in log, (label, log)
        if action:
            assert f'; active action: {action}\n' in log, (label, log)
        if label != 'denied':
            assert f'coalition {group} threads before kill:' in log, log
        if label in ('terminal', 'warmup'):
            assert sum(str(child) in line.split() for line in log.splitlines()) >= 2, log
        if label == 'fanout':
            cpu = int(re.search(r'CPU limit exceeded \((\d+) us\)', log)[1])
            assert cpu >= (case_watch.CPU_US if limits else 2_000_000), log
        if reason == 'wall limit exceeded':
            assert elapsed >= (case_watch.WALL_US / 1e6 if limits else 5), elapsed
    else:
        row = json.loads((root / 'report').read_text())
        cpu = row['timing']['cpu_us']
        assert row['status'] == 'pass' and cpu >= minimum, row
    detail = f'{cpu} CPU us' if not reason or label == 'fanout' else reason
    print(f'{label}: {detail}, {elapsed:.2f}s wall, action={action}; {service}, coalition {group} and processes gone',
          flush=True)
    return group


def main(limits):
    if sys.platform != 'darwin' or not __debug__:
        sys.exit('requires macOS and Python assertions')
    with TemporaryDirectory() as tmp:
        base = Path(tmp).resolve()
        compile_fixtures(base)
        subprocess.run([sys.executable, '-B', check_cases.__file__, '--check-coalitions'], check=True)
        probe(base, 'denied', limits, reason='cannot verify dedicated launchd resource coalition', action='setup')
        with ThreadPoolExecutor(6) as pool:
            jobs = [pool.submit(probe, base, name, limits, reason='wall limit exceeded', action=action)
                    for name, action in [('setup', 'setup'), ('comparison', 'doc: comparison'),
                                         ('terminal', 'run: main & tty input.txt'),
                                         ('warmup', 'shared C: build --release --sanitize=thread (main.kova)')]]
            jobs.append(pool.submit(probe, base, 'fanout', limits, reason='CPU limit exceeded',
                                    action='test_default: fanout'))
            jobs.append(pool.submit(probe, base, 'reaped-abort', limits))
            for name, minimum in [('auto-reap', 145_000), ('re-exec', 290_000), ('asan', 580_000), ('tsan', 580_000)]:
                jobs.append(pool.submit(probe, base, name, limits, minimum=minimum))
            for name, reason, action in [('detached', 'surviving descendant', 'format: detached'),
                                         ('coordinator', 'case coordinator exited', 'test_default: coordinator'),
                                         ('supervisor', 'supervisor exited (-9)', 'test_default: supervisor')]:
                jobs.append(pool.submit(probe, base, name, limits, reason=reason, action=action))
            groups = set()
            errors = []
            for job in jobs:
                try:
                    groups.add(job.result())
                except Exception as exc:
                    errors.append(exc)
            if errors:
                raise ExceptionGroup('watchdog qualification failed', errors)
            assert len(groups) == len(jobs)


if __name__ == '__main__':
    if sys.argv[1:2] == ['coordinate']:
        coordinate(Path(sys.argv[2]), int(sys.argv[3]))
    if sys.argv[1:] not in ([], ['--limits']):
        sys.exit(__doc__)
    main(bool(sys.argv[1:]))
