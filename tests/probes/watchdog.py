"""Run one watchdog and reap even descendants that leave its process group.

On Linux this process is the probe's subreaper, so every descendant left over ends here. macOS has
no subreaper: what is left of the probe's process group is killed, and one that left the group escapes."""

from contextlib import suppress
import ctypes
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


PF_EXITING = 0x4  # Linux include/linux/sched.h: the task has begun to exit.


def exiting(pid):
    """Whether `pid` has begun to exit (PF_EXITING, the flags field of /proc/PID/stat) and so becomes a zombie
    on its own. A Bash process substitution's shell can be one when the probe ends: its reader saw end of file
    as the kernel closed the shell's files, before the shell is a zombie, and Bash doesn't wait for it."""
    try:
        stat = Path(f'/proc/{pid}/stat').read_text()
    except OSError:
        return True  # Already gone.
    # The command name, in parentheses, may hold spaces and parentheses: the fields start after the last `)`.
    return bool(int(stat.rpartition(')')[2].split()[6]) & PF_EXITING)


def reap_leftovers():
    # As a subreaper with no other work, any remaining child belongs to this
    # probe. Killing an adopted parent brings its children here on the next pass.
    deadline = time.monotonic() + 5
    leaked = False
    while True:
        try:
            pid, _ = os.waitpid(-1, os.WNOHANG)
        except ChildProcessError:
            return leaked
        if pid:
            continue  # An already-exited child (e.g. a Bash process substitution) is not a leak.
        late = time.monotonic() >= deadline
        for pid_text in Path('/proc/thread-self/children').read_text().split():
            pid = int(pid_text)
            # We are the only waiter: a child keeps its PID until this process reaps it.
            # One still exiting is waited for, as one already exited is; one alive is a leak.
            if os.waitid(os.P_PID, pid, os.WEXITED | os.WNOHANG | os.WNOWAIT) is None and (late or not exiting(pid)):
                with suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGKILL)
                    leaked = True
        if late:
            print('watchdog: could not reap all probe descendants', file=sys.stderr)
            return True
        time.sleep(0.01)


def kill_group_leftovers(group):
    """Kills what is left of the probe's process group (macOS); whether there was any.

    A group whose members have all exited but are not yet reaped still exists: macOS's killpg skips
    those zombies (and members so far into exiting that it can no longer look them up) and, having
    signalled no one, fails with EPERM (xnu, bsd/kern/kern_sig.c, killpg1), where Linux succeeds.
    A zombie or an exiting member is no leftover, as on Linux; a live member it may not signal is one."""
    try:
        os.killpg(group, signal.SIGKILL)
    except ProcessLookupError:
        return False
    except PermissionError:
        live = live_group_members(group)
        if live:
            print(f'watchdog: may not kill probe group members {live}', file=sys.stderr)
        return bool(live)
    return True


def live_group_members(group):
    # `stat` is the state letter, then flags: Z is a zombie; on macOS, flag E is a process exiting.
    listing = subprocess.run(['ps', '-A', '-o', 'pid=,pgid=,stat='], capture_output=True, text=True,
                             check=True).stdout
    return [int(pid) for pid, pgid, state in map(str.split, listing.splitlines())
            if int(pgid) == group and not state.startswith('Z') and 'E' not in state]


def main(argv):
    subreaper = sys.platform.startswith('linux')
    if subreaper:
        libc = ctypes.CDLL(None, use_errno=True)
        if libc.prctl(36, 1, 0, 0, 0) != 0:  # PR_SET_CHILD_SUBREAPER
            raise OSError(ctypes.get_errno(), 'PR_SET_CHILD_SUBREAPER')
    cancelled = False

    def stop(_signum, _frame):
        nonlocal cancelled
        cancelled = True

    signal.signal(signal.SIGTERM, stop)
    child = subprocess.Popen(argv, start_new_session=True)
    sent_term = False
    while (code := child.poll()) is None:
        if cancelled and not sent_term:
            # GNU timeout forwards TERM to its own group and applies the kill grace.
            child.terminate()
            sent_term = True
        try:
            code = child.wait(timeout=0.05)
            break
        except subprocess.TimeoutExpired:
            pass
    if reap_leftovers() if subreaper else kill_group_leftovers(child.pid):
        print('watchdog: probe left descendants; cleaned up by PID', file=sys.stderr)
        if not code:
            code = 1
    return 128 - code if code < 0 else code


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
