"""Run one watchdog and reap even descendants that leave its process group.

On Linux this process is the probe's subreaper, so every descendant left over ends here. macOS has
no subreaper: what is left of the probe's process group is killed, and one that left the group escapes."""

import os
from pathlib import Path
import signal
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'tools'))
import process_group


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


def progress():
    # run.py gives each probe its own log and runs it in its own TMPDIR. Even a silent build
    # creates and removes files there. The outer wall limit still stops a noisy loop.
    return os.fstat(1).st_size, os.stat('.').st_mtime_ns


def main(argv, idle=150):
    subreaper = process_group.adopt_orphans()
    cancelled = False

    def stop(_signum, _frame):
        nonlocal cancelled
        cancelled = True

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGCHLD, signal.SIG_DFL)
    last, since = progress(), time.monotonic()
    child = subprocess.Popen(argv, start_new_session=True)
    stalled = False
    # On macOS keep the leader's PID reserved through killpg, even after timeout exits.
    while os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT) is None:
        now, current = time.monotonic(), progress()
        if current != last:
            last, since = current, now
        if cancelled or now - since >= idle:
            if not cancelled:
                stalled = True
                print(f'watchdog: no output or change in the work directory for {idle} s', file=sys.stderr)
            # GNU timeout forwards TERM to its own group and applies the kill grace.
            os.kill(child.pid, signal.SIGTERM)
            os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOWAIT)
            break
        time.sleep(0.05)
    leftover = not subreaper and kill_group_leftovers(child.pid)
    code = child.wait()
    if leftover or (subreaper and process_group.reap_leftovers()):
        print('watchdog: probe left descendants; cleaned up by PID', file=sys.stderr)
        if not code:
            code = 1
    if stalled:
        return 124
    return 128 - code if code < 0 else code


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
