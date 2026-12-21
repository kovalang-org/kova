"""Case budgets. Each watchdog outlives the coordinator if necessary to drain its case."""

import ctypes
import json
import os
from pathlib import Path
import select
import signal
import sys
from tempfile import TemporaryDirectory
import time
import traceback

CPU_US = 60_000_000
WALL_US = 300_000_000


def group_root():
    path = next(line[3:] for line in Path('/proc/self/cgroup').read_text().splitlines() if line.startswith('0::'))
    return Path('/sys/fs/cgroup') / path.lstrip('/')


def field(path, key):
    return int(dict(line.split() for line in path.read_text().splitlines())[key])


def wait_sites(group):
    sites = []
    for pid in (group / 'cgroup.procs').read_text().split():
        for path in Path('/proc', pid, 'task').glob('*/wchan'):
            try:
                state = path.with_name('stat').read_text().rsplit(')', 1)[1].split()[0]
                sites.append(f'{pid}/{path.parent.name}: state {state}, wchan: {path.read_text().strip()}')
            except OSError:  # exited during collection
                pass
    return '\n'.join(sites)


def drain(group):
    (group / 'cgroup.kill').write_text('1')
    deadline = time.monotonic() + 30
    while field(group / 'cgroup.events', 'populated'):
        if time.monotonic() >= deadline:
            raise RuntimeError(f'{group} still populated after kill: {wait_sites(group)}')
        time.sleep(.01)


def watch(parent_fd, group, work, run):
    # Adopt and reap orphans, including children that created a new session.
    if ctypes.CDLL(None).prctl(36, 1, 0, 0, 0):  # PR_SET_CHILD_SUBREAPER
        raise RuntimeError('cannot become a child subreaper')
    if not os.access(group / 'cgroup.kill', os.W_OK):
        raise PermissionError(f'need delegated cgroup v2 with cgroup.kill: {group}')
    result = work / 'result'
    poll = select.poll()
    poll.register(parent_fd, select.POLLIN)
    start = time.monotonic_ns()
    # No fixture code (including setup) runs until the worker is in its group.
    read, write = os.pipe()
    pid = os.fork()
    if not pid:
        try:
            os.close(write)
            if os.read(read, 1) != b'1':
                os._exit(1)
            os.close(read)
            os.setsid()
            for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
                signal.signal(sig, signal.SIG_DFL)
            result.write_text(json.dumps(run(work)))
            os._exit(0)
        except BaseException:
            traceback.print_exc()
            os._exit(1)
    os.close(read)
    problem = status = None
    try:
        (group / 'cgroup.procs').write_text(str(pid))
        poll.register(os.pidfd_open(pid), select.POLLIN)
        os.write(write, b'1')
        wall = 0
        while True:
            events = dict(poll.poll(min(50, (WALL_US - wall + 999) // 1000)))
            wall = (time.monotonic_ns() - start) // 1000
            if parent_fd in events:
                raise RuntimeError('case coordinator exited')
            if field(group / 'cpu.stat', 'usage_usec') >= CPU_US or wall >= WALL_US:
                problem = f'thread wait sites before kill:\n{wait_sites(group)}'
                break
            if events:
                # populated can still include the exiting worker when its pidfd fires.
                # Once reaped, any live child of this subreaper is a leftover.
                _, status = os.waitpid(pid, 0)
                try:
                    while os.waitpid(-1, os.WNOHANG)[0]:
                        pass
                    problem = f'surviving descendant: {wait_sites(group)}'
                except ChildProcessError:
                    pass
                break
    finally:
        os.close(write)
        drain(group)
        if status is None:
            _, status = os.waitpid(pid, 0)
        try:
            while True:
                os.wait()
        except ChildProcessError:
            pass
    cpu = field(group / 'cpu.stat', 'usage_usec')
    if cpu >= CPU_US:
        problem = f'CPU limit ({CPU_US / 1e6:g} s) exceeded; {problem or "detected after exit"}'
    elif wall >= WALL_US:
        problem = f'wall limit ({WALL_US / 1e6:g} s) exceeded; {problem}'
    if status or problem:
        active = work / 'active'
        raise RuntimeError(f'{problem or f"worker status {status}"}; cpu_us: {cpu}; active action: '
                           f'{active.read_text() if active.exists() else "setup"}')
    return json.loads(result.read_text()), dict(cpu_us=cpu, wall_us=wall)


def dispatch_order(jobs, cases):
    """Start the most builds first, keeping input order on ties and with one worker."""
    def builds(index):
        return sum(1 for name in ('tests.txt', 'runs.txt') if (cases[index] / name).is_file()
                   for line in (cases[index] / name).read_bytes().split(b'\n') if line and not line.startswith(b'#'))

    order = range(len(cases))
    return sorted(order, key=builds, reverse=True) if jobs > 1 else order


def within_budget(cost, *, fix=False):
    wall, cpu = cost['wall_us'], cost['cpu_us']
    if type(wall) is not int or not 0 <= wall < WALL_US:
        return False
    # The compiler measures in-process fix CPU only on Linux. Keep its
    # explicit null on Darwin; action and coalition CPU are still required.
    if fix and sys.platform == 'darwin' and cpu is None:
        return True
    return type(cpu) is int and 0 <= cpu < CPU_US


def read_result(path):
    data = json.loads(path.read_text())
    if not (isinstance(data, list) and len(data) == 2 and isinstance(data[1], dict)
            and data[1].keys() == {'cpu_us', 'wall_us'} and within_budget(data[1])):
        raise ValueError('invalid watchdog result')
    return data


def report_failure(case, exc):
    # Watchdogs share stderr. print() writes the newline separately, so a
    # concurrent timeout can append its FAIL header to the active action.
    sys.stderr.write(f'FAIL {case.name}: {exc}\n')
    sys.stderr.flush()


def guarded(jobs, cases, run):
    """Emit whole results in input order, not completion order. Linux forks from a single thread."""
    if sys.platform == 'darwin':
        import case_darwin
        yield from case_darwin.guarded(jobs, cases, run, CPU_US, WALL_US)
        return
    # An inherited SIG_IGN auto-reaps both watchdogs and workers before waitpid.
    if signal.getsignal(signal.SIGCHLD) == signal.SIG_IGN:
        signal.signal(signal.SIGCHLD, signal.SIG_DFL)
    parent = os.pidfd_open(os.getpid())
    root = group_root()
    pending = {}
    ready = {}
    sent = 0
    with TemporaryDirectory(prefix='kova-cases-') as scratch:
        for started, index in enumerate(dispatch_order(jobs, cases), 1):
            case = cases[index]
            group = root / f'{Path(scratch).name}-{index}'
            path = Path(scratch) / str(index)
            pid = os.fork()
            if not pid:
                try:
                    # A group kill of the coordinator must leave the watchdog alive to drain even detached children.
                    os.setsid()
                    with TemporaryDirectory(prefix='kova-worker-') as tmp:
                        group.mkdir()
                        try:
                            data = watch(parent, group, Path(tmp), lambda work: run(case, work))
                        finally:
                            group.rmdir()
                    path.write_text(json.dumps(data))
                    os._exit(0)
                except (OSError, RuntimeError) as exc:
                    report_failure(case, exc)
                    os._exit(1)
                except BaseException:
                    traceback.print_exc()
                    os._exit(1)
            pending[pid] = index, group, path
            while len(pending) >= jobs or (pending and started == len(cases)):
                pid, status = os.wait()
                slot, group, path = pending.pop(pid)
                if status:
                    if group.exists():
                        drain(group)
                        group.rmdir()
                    ready[slot] = None
                else:
                    try:
                        ready[slot] = read_result(path)
                    except (OSError, ValueError) as exc:
                        report_failure(cases[slot], exc)
                        ready[slot] = None
                while sent in ready:
                    yield cases[sent], ready.pop(sent)
                    sent += 1
    os.close(parent)
