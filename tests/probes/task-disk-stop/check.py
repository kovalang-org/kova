"""Hold the lock from outside the runtime, including across an export's return."""
import fcntl
from pathlib import Path
import subprocess
import sys
import time

binary = sys.argv[1]
Path("tree/child").mkdir(parents=True)
Path("tree/child/entry").touch()
Path("tree/sibling").touch()
for case in ("fifo", "root", "child"):
    subprocess.run([binary, case], check=True, timeout=5)


def waiter(mode):
    return subprocess.Popen([binary, mode], stdout=subprocess.PIPE, text=True)


def acquired(child):
    out, _ = child.communicate(timeout=5)
    assert child.returncode == 0 and out.startswith("locked "), out
    return int(out.split()[1])


with open("lock", "w") as lock:
    fcntl.flock(lock, fcntl.LOCK_EX)
    start = time.monotonic_ns()
    child = waiter("timeout")
    time.sleep(0.3)
    released = time.monotonic_ns()
    fcntl.flock(lock, fcntl.LOCK_UN)
    out, _ = child.communicate(timeout=5)
    assert child.returncode == 0, out
    timeout, when, locked, stamp = out.split()
    assert timeout == "timeout" and int(when) < released and locked == "locked", out
    got = int(stamp)
    print(f"timeout {(int(when) - start) / 1e6:.2f} ms; handoff {(got - released) / 1e6:.2f} ms")
    assert got >= released

    # A stream of short holds must not leave one writer sleeping through
    # the handoffs until its deadline. Every process holds for 10 ms.
    fcntl.flock(lock, fcntl.LOCK_EX)
    children = [waiter("wait") for _ in range(12)]
    fcntl.flock(lock, fcntl.LOCK_UN)
    times = sorted(acquired(child) for child in children)
    assert all(b - a >= 10_000_000 for a, b in zip(times, times[1:])), times
    print(f"12 writers: {(times[-1] - times[0]) / 1e6:.2f} ms from first to last")
