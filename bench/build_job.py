"""Run and account for build commands, including inside the Kova via C replay's sandbox."""

from contextlib import nullcontext
import json
import os
from pathlib import Path
import shlex
import subprocess as sp
import sys
import time


TAIL_LINES = 12


def with_tail(head, output):
    """An error's first line, then the last non-blank lines of what failed printed, indented."""
    tail = [line for line in output.splitlines() if line.strip()][-TAIL_LINES:]
    return '\n'.join([head, *('    ' + line for line in tail)])


def read_log(log):
    try:
        return log.read_text(errors='replace')
    except OSError:
        return ''


def failure(argv, code, output='', log=None):
    """A failed command's error: the command, its exit status, where its log is, and the log's last lines."""
    return with_tail(f'`{shlex.join(map(str, argv))}` exited {code}' + (f'; see {log}' if log else ''), output)


def logged_failure(argv, code, log):
    return failure(argv, code, read_log(log), log)


def artifact(path):
    try:
        st = path.stat()
    except FileNotFoundError:
        return None
    return st.st_dev, st.st_ino, st.st_mtime_ns, st.st_ctime_ns


def job(info, output, smoke):
    # Like GNU time's %U/%S/%M in the old build tool, but with microsecond CPU precision.
    user = system = rss = 0
    exe = Path(info['exe'])
    before = artifact(exe)
    where = f'; see {output}' if output else ''
    with (output.open('w') if output else nullcontext(sys.stderr)) as log:
        start = time.monotonic_ns()
        for step in info['steps']:
            if 'rename' in step:
                src, dst = map(Path, step['rename'])
                src.rename(dst)
                continue
            p = sp.Popen(step['argv'], cwd=step.get('cwd', info.get('cwd')), env=info['env'], stdout=log, stderr=log,
                         stdin=sp.DEVNULL)
            _, status, usage = os.wait4(p.pid, 0)
            p.returncode = os.waitstatus_to_exitcode(status)
            if p.returncode:
                log.flush()
                return {'error': logged_failure(step['argv'], p.returncode, output) if output else
                        failure(step['argv'], p.returncode)}
            user += round(usage.ru_utime * 1e6)
            system += round(usage.ru_stime * 1e6)
            rss = max(rss, usage.ru_maxrss)
        wall = time.monotonic_ns() - start
    if not exe.is_file() or not os.access(exe, os.X_OK):
        return {'error': f'no executable at {exe}{where}'}
    if before == artifact(exe):
        return {'error': f'build did not refresh {exe}{where}'}
    return {} if smoke else dict(user_us=user, sys_us=system, cpu_us=user + system, max_rss_kib=rss,
                                 wall_ns=wall)


if __name__ == '__main__':
    plan = json.loads(Path(sys.argv[1]).read_text())
    print(json.dumps(job(plan, None, plan['smoke'])))
