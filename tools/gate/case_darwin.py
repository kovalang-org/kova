"""One transient launchd job per case. The supervisor and coordinator are outside it.

The coordinator owns the scratch directory and the write end of the liveness
pipe. The supervisor publishes identity before admitting work, and a receipt
only after removing the job. A parked leader keeps the kernel counters alive
and checks for live descendants at worker exit, not at the next poll.
"""

from concurrent.futures import ThreadPoolExecutor, as_completed
from dataclasses import asdict
import json
import os
from pathlib import Path
import plistlib
import resource
import select
import shutil
import signal
import subprocess
import sys
from tempfile import TemporaryDirectory
import time
import uuid

import case_coalition as kernel
import case_watch


DOMAIN = f'user/{os.getuid()}'
PYTHON = [sys.executable, '-B', '-u', str(Path(__file__).resolve())]


def put(path, value):
    pending = path.with_suffix('.pending')
    pending.write_text(json.dumps(value, default=str))
    pending.replace(path)


def get(path):
    return json.loads(path.read_text())


def worker(root):
    # Nothing from a fixture, including setup, runs until both watchdogs can
    # recover the job and the supervisor has verified its accounting.
    signal.alarm(15)  # Even interrupted admission cannot strand an unarmed worker.
    (root / 'ready').touch()
    while not (root / 'go').exists():
        time.sleep(.005)
    signal.alarm(0)
    os.setsid()
    import case_cache
    import check_cases
    request = get(root / 'request')
    (root / 'request').unlink()  # includes the coordinator environment
    options = request['options']
    if request['entry'] == 'Probe':
        run = check_cases.Probe()
    elif request['entry'] == 'Run':
        options['kova'] = Path(options['kova'])
        options['shared'] = Path(options['shared'])
        run = check_cases.Run(**options)
    elif request['entry'] == 'Build':
        options['kova'] = Path(options['kova'])
        run = case_cache.Build(**options)
    else:
        raise ValueError('unknown case entry')
    put(root / 'result', run(Path(request['case']), root / 'work'))


def remaining_tasks(parked, case):
    # Crash reporting can retain reaped Mach tasks without live PIDs. Only
    # the kernel count proves retirement; the supervisor's CPU and wall
    # limits still apply until we publish exit. A slow report isn't a PID.
    group = kernel.coalition(parked)
    start = time.monotonic()
    first_seen = None
    while True:
        active, _ = kernel.usage(group)
        if active <= 1:
            elapsed = time.monotonic() - start
            if elapsed >= 15:
                print(f'{case}: coalition {group} settled after {elapsed:.3f}s', file=sys.stderr)
            return active
        members = kernel.members(group)
        if members == [parked]:
            first_seen = None
        else:
            # A child still exiting can appear in the first scan.
            now = time.monotonic()
            if first_seen is None:
                first_seen = now
            elif now - first_seen >= 1:
                print(f'coalition {group} after {now - start:.3f}s: '
                      f'{active} tasks, leader {parked}, members {members}', file=sys.stderr)
                return active
        time.sleep(.05)


def leader(root):
    # launchd owns this process. Keep it parked even if the worker crashes:
    # otherwise the kernel may retire the accounting before the last sample.
    request = get(root / 'request')
    for limit, pair in request['limits']:
        if resource.getrlimit(limit) != tuple(pair):
            resource.setrlimit(limit, pair)
    child = subprocess.Popen([*PYTHON, 'worker', root], env=request['env'], cwd=request['cwd'])
    put(root / 'pids', [os.getpid(), child.pid])
    status = child.wait()
    put(root / 'exit', [status, remaining_tasks(os.getpid(), Path(request["case"]).name) if not status else None])
    signal.pause()


class Job:
    def __init__(self, root, label):
        self.root = root
        self.label = label
        self.service = DOMAIN + '/' + label

    def ctl(self, *args):
        # A hosted Mac under load has taken more than 5 s to answer.
        return subprocess.run(['/bin/launchctl', *args], capture_output=True, text=True, timeout=30)

    def start(self):
        plist = self.root / 'job.plist'
        plist.write_bytes(plistlib.dumps(dict(Label=self.label, LimitLoadToSessionType='Background',
                                             ProgramArguments=[*PYTHON, 'leader', str(self.root)],
                                             # Else launchd gives the job a lower priority than ordinary
                                             # processes, and on a busy Mac it hardly runs.
                                             ProcessType='Interactive',
                                             RunAtLoad=True, ExitTimeOut=1,
                                             StandardErrorPath=str(self.root / 'stderr'))))
        self.ctl('bootstrap', DOMAIN, plist).check_returncode()
        deadline = time.monotonic() + 10
        while not (self.root / 'ready').exists() or not (self.root / 'pids').exists():
            if time.monotonic() >= deadline:
                raise RuntimeError('worker startup timed out')
            check_parent(.01)
        parked, child = get(self.root / 'pids')
        group = kernel.coalition(parked)
        outside = kernel.coalition(os.getpid())
        if (not outside or not group or group == outside or kernel.usage(group)[0] != 2
                or not kernel.can_signal(group, parked) or not kernel.can_signal(group, child)):
            raise RuntimeError('cannot verify dedicated launchd resource coalition')
        # The coordinator can now recover even a detached child after losing
        # the supervisor. No process may start fixture work before this rename.
        put(self.root / 'identity', [group, parked])
        return group, parked

    def problem(self, message):
        active = self.root / 'work/active'
        print(f'{self.label}: {message}; active action: {active.read_text() if active.exists() else "setup"}',
              file=sys.stderr, flush=True)
        if (self.root / 'identity').exists():
            group, _ = get(self.root / 'identity')
            print(f'coalition {group} threads before kill:\n{kernel.threads(group)}', file=sys.stderr, flush=True)

    def remove(self, *, recovery=False):
        deadline = time.monotonic() + 30
        identity = self.root / 'identity'
        group = None
        try:
            if identity.exists():
                group, parked = get(identity)
                # A dead supervisor may already have removed the leader or
                # the whole job. Recovery can never credit the result; only
                # require proof of emptiness and service removal below.
                if not recovery:
                    kernel.drain(group, parked, deadline)
        finally:
            # bootout can leave detached descendants. Even if the leader died
            # early, use the saved resource ID to finish the drain.
            try:
                self.ctl('bootout', self.service)
            finally:
                if group:
                    kernel.drain(group, None, deadline)
                # bootout can return while launchd is still removing the service.
                while self.ctl('print', self.service).returncode != 113:
                    if time.monotonic() >= deadline:
                        raise RuntimeError(f'cannot verify removal of {self.service}')
                    time.sleep(.1)

    def watch(self, cpu_us, wall_us):
        group, parked = self.start()
        check_parent(0)
        start = time.monotonic_ns()
        (self.root / 'go').touch()
        while True:
            check_parent(0)
            finished = (self.root / 'exit').exists()
            _, cpu = kernel.usage(group)
            wall = (time.monotonic_ns() - start) // 1000
            if cpu >= cpu_us:
                raise RuntimeError(f'CPU limit exceeded ({cpu} us)')
            if wall >= wall_us:
                raise RuntimeError(f'wall limit exceeded ({wall} us)')
            if kernel.coalition(parked) != group:
                raise RuntimeError('lost launchd leader')
            if finished:
                status, remaining = get(self.root / 'exit')
                if status:
                    raise RuntimeError(f'worker status {status}')
                if remaining != 1:
                    raise RuntimeError('surviving descendant')
                # Exit can race the last periodic sample. Take the final one
                # after the worker has been reaped, with only the leader live.
                active, cpu = kernel.usage(group)
                if active != 1 or kernel.coalition(parked) != group:
                    raise RuntimeError('cannot verify final accounting')
                if cpu >= cpu_us:
                    raise RuntimeError(f'CPU limit exceeded after exit ({cpu} us)')
                return get(self.root / 'result'), dict(cpu_us=cpu, wall_us=wall)
            check_parent(min(.05, (wall_us - wall) / 1e6))

    def supervise(self, cpu_us, wall_us):
        try:
            receipt = self.watch(cpu_us, wall_us)
        except Exception as exc:
            self.problem(exc)
            sys.exit(1)
        finally:
            self.remove()
            (self.root / 'removed').touch()
        put(self.root / 'receipt', receipt)


def check_parent(timeout):
    if select.select([0], [], [], timeout)[0]:
        raise RuntimeError('case coordinator exited')


def supervise(case, run, cpu_us, wall_us):
    with TemporaryDirectory(prefix='kova-job-') as tmp:
        root = Path(tmp).resolve()
        (root / 'work').mkdir()
        job = Job(root, 'org.kovalang.case.' + uuid.uuid4().hex)
        limits = [(key, resource.getrlimit(key)) for key in (resource.RLIMIT_STACK, resource.RLIMIT_CORE,
                                                            resource.RLIMIT_NOFILE)]
        limits.extend([(resource.RLIMIT_FSIZE, (1 << 30, 1 << 30)), (resource.RLIMIT_CPU, (60, 60))])
        put(root / 'request', dict(case=case, entry=type(run).__name__, options=asdict(run),
                                   cwd=Path.cwd(), env=dict(os.environ), limits=limits))
        # stdin is a private liveness pipe. Popen creates non-inheritable
        # writers; no other supervisor, launchd job or worker keeps it open.
        with subprocess.Popen([*PYTHON, 'watch', root, job.label, str(cpu_us), str(wall_us)],
                              stdin=subprocess.PIPE, start_new_session=True) as proc:
            try:
                status = proc.wait(timeout=wall_us / 1e6 + 60)  # allow startup and drain
            except subprocess.TimeoutExpired:
                proc.kill()
                status = proc.wait()
        if not (root / 'removed').exists():
            try:
                job.problem(f'FAIL {case.name}: supervisor exited ({status})')
            finally:
                job.remove(recovery=True)
            return None
        log = root / 'stderr'
        if log.exists():
            sys.stderr.buffer.write(log.read_bytes())
        if status or not (root / 'receipt').exists():
            print(f'FAIL {case.name}: supervisor status {status}, no successful receipt', file=sys.stderr)
            return None
        return get(root / 'receipt')


def guarded(jobs, cases, run, cpu_us, wall_us):
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        pending = {pool.submit(supervise, cases[i], run, cpu_us, wall_us): i
                   for i in case_watch.dispatch_order(jobs, cases)}
        ready = {}
        sent = 0
        for future in as_completed(pending):
            try:
                result = future.result()
            except Exception as exc:  # this case has no result; the others still run
                print(f'FAIL {cases[pending[future]].name}: {type(exc).__name__}: {exc}', file=sys.stderr, flush=True)
                result = None
            ready[pending[future]] = result
            while sent in ready:
                yield cases[sent], ready.pop(sent)
                sent += 1


if __name__ == '__main__':
    mode, path, *args = sys.argv[1:]
    if mode == 'watch':
        signal.signal(signal.SIGCHLD, signal.SIG_DFL)
        try:
            Job(Path(path), args[0]).supervise(int(args[1]), int(args[2]))
        finally:
            if select.select([0], [], [], 0)[0]:  # no coordinator left to remove the scratch
                shutil.rmtree(path)
    elif mode == 'leader':
        leader(Path(path))
    elif mode == 'worker':
        worker(Path(path))
