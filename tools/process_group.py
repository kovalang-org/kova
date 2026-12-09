"""Signal a child's process group as cleanup, where nothing is judged by what is left of it."""

import os


def signal_group(group, sig):
    """Sends `sig` to process group `group`, if any member can still take it.

    A group that is gone is no error (ESRCH), and neither is one whose members have all exited but are not yet
    reaped: macOS's killpg skips those zombies (and members so far into exiting that it can no longer look them
    up) and, having signalled no one, fails with EPERM (xnu, bsd/kern/kern_sig.c, killpg1), where Linux
    succeeds. EPERM's other cause, a live member this user may not signal, is beyond a cleanup's reach too. A
    caller that judges leftovers lists the group's live members instead (tests/probes/watchdog.py)."""
    try:
        os.killpg(group, sig)
    except (ProcessLookupError, PermissionError):
        pass
