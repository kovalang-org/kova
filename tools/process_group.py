"""Signal a child's group and, on Linux, take responsibility for children that leave it."""

from contextlib import suppress
import ctypes
import os
from pathlib import Path
import signal
import sys
import time


def signal_group(group, sig):
    """Sends `sig` to process group `group`, if any member can still take it.

    A group that is gone is no error (ESRCH), and neither is one whose members have all exited but are not yet
    reaped: macOS's killpg skips those zombies (and members so far into exiting that it can no longer look them
    up) and, having signalled no one, fails with EPERM (xnu, bsd/kern/kern_sig.c, killpg1), where Linux
    succeeds. EPERM's other cause, a live member this user may not signal, is beyond a cleanup's reach too. A
    caller that judges leftovers lists the group's live members instead (tests/probes/watchdog.py).

    Group 1 is refused: killpg(1) is kill(-1), every process of this user. A mock's `pid` counts as 1."""
    if type(group) is not int or group <= 1:
        raise ValueError(f'not a child\'s process group: {group!r}')
    try:
        os.killpg(group, sig)
    except (ProcessLookupError, PermissionError):
        pass


def adopt_orphans():
    """On Linux every detached descendant of this process will become its child."""
    subreaper = sys.platform.startswith('linux')
    if subreaper:
        if int(os.readlink('/proc/self')) != os.getpid() or not os.access('/proc/thread-self/children', os.R_OK):
            raise RuntimeError('need /proc mounted for this PID namespace with child lists')
        libc = ctypes.CDLL(None, use_errno=True)
        if libc.prctl(36, 1, 0, 0, 0) != 0:  # PR_SET_CHILD_SUBREAPER
            raise OSError(ctypes.get_errno(), 'PR_SET_CHILD_SUBREAPER')
    return subreaper


PF_EXITING = 0x4  # Linux include/linux/sched.h: the task has begun to exit.


def exiting(pid):
    """Whether `pid` has begun to exit (PF_EXITING, the flags field of /proc/PID/stat) and so becomes a zombie
    on its own. A Bash process substitution's shell can be one when the probe ends: its reader saw end of file
    as the kernel closed the shell's files, before the shell is a zombie, and Bash doesn't wait for it."""
    try:
        stat = Path(f'/proc/{pid}/stat').read_text(errors='replace')
    except OSError:
        return True  # Already gone.
    # The command name, in parentheses, may hold spaces and parentheses: the fields start after the last `)`.
    return bool(int(stat.rpartition(')')[2].split()[6]) & PF_EXITING)


def reap_leftovers():
    # As a subreaper with no other work, any remaining child belongs to this
    # run. Killing an adopted parent brings its children here on the next pass.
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
            print('could not reap all descendants', file=sys.stderr)
            return True
        time.sleep(0.01)
