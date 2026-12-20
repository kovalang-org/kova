"""Darwin resource coalitions. Enumeration finds signal targets, never proves emptiness."""

import ctypes as c
from functools import cache
import signal
import subprocess
import time


# Private libSystem interfaces. Require the kernel to account for the parked
# leader and its worker before admission; never substitute process-tree totals.
lib = c.CDLL(None, use_errno=True)


@cache
def timebase():
    ratio = (c.c_uint * 2)()
    if lib.mach_timebase_info(ratio) or not all(ratio):
        raise RuntimeError('missing Mach timebase')
    return ratio


def coalition(pid):
    info = (c.c_uint64 * 16)()
    # PROC_PIDCOALITIONINFO: the resource ID is first.
    if lib.proc_pidinfo(pid, 20, c.c_uint64(0), info, c.sizeof(info)) >= 40:
        return info[0]


def usage(group):
    # coalition_resource_usage: tasks started, exited, time nonempty, CPU ticks.
    info = (c.c_uint64 * 128)()
    if lib.coalition_info_resource_usage(c.c_uint64(group), info, c.c_size_t(c.sizeof(info))):
        raise OSError(c.get_errno(), f'cannot sample coalition {group}')
    if not info[0] or info[1] > info[0] or not info[3]:
        raise RuntimeError(f'invalid coalition accounting: {list(info[:4])}')
    numer, denom = timebase()
    return info[0] - info[1], info[3] * numer // (1000 * denom)


def token(group, pid):
    self_port = c.c_uint.in_dll(lib, 'mach_task_self_')
    port = c.c_uint()
    if lib.task_name_for_pid(self_port, pid, c.byref(port)):
        return None
    try:
        audit = (c.c_uint * 8)()
        count = c.c_uint(len(audit))
        if lib.task_info(port, 15, audit, c.byref(count)) == 0 and count.value == len(audit):  # TASK_AUDIT_TOKEN
            if audit[5] == pid and coalition(pid) == group:
                return audit
    finally:
        lib.mach_port_deallocate(self_port, port)


def can_signal(group, pid):
    # Unlike kill(2), proc_signal_with_audittoken rejects signal zero.
    audit = token(group, pid)
    return audit is not None and lib.proc_signal_with_audittoken(audit, signal.SIGCONT) == 0


def members(group):
    pids = (c.c_int * 65536)()
    count = lib.proc_listallpids(pids, c.sizeof(pids))
    if not 0 < count < len(pids):
        raise RuntimeError('incomplete process list')
    return [pid for pid in pids[:count] if pid > 1 and coalition(pid) == group]


def threads(group):
    pids = members(group)
    if not pids:
        return 'no live processes'
    return subprocess.run(['/bin/ps', '-M', '-o', 'pid,state,wchan,comm', '-p', ','.join(map(str, pids))],
                          capture_output=True, text=True, errors='replace', timeout=2).stdout


def drain(group, leader, deadline):
    """Keep the leader for a final sample. After bootout require kernel destruction or zero active tasks."""
    while True:
        try:
            active, _ = usage(group)
        except (OSError, RuntimeError) as exc:
            if leader:
                raise  # bootout and continue by saved ID, but never credit this case
            if isinstance(exc, ProcessLookupError):
                return
            # Even a failed sample must not prevent token cleanup. Only a
            # positive accounting result or ESRCH can end the rescan.
            active = None
        if leader and coalition(leader) != group:
            raise RuntimeError(f'lost parked leader {leader} of coalition {group}')
        if active == int(bool(leader)):
            return
        if time.monotonic() >= deadline:
            raise RuntimeError(f'coalition {group} still has {active} tasks')
        for pid in members(group):
            if pid != leader and (audit := token(group, pid)) is not None:
                # The task can exit or exec between any two calls. The kernel
                # checks the token version; a stale signal just needs a rescan.
                lib.proc_signal_with_audittoken(audit, signal.SIGKILL)
        time.sleep(.01)
