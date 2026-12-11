#!/usr/bin/env bash
set -euo pipefail
probe=$(dirname "$(realpath "$0")")
fixture=$probe/../../cases/tooling/dev_io_worker_held
kova=$(realpath "${1:-$(dirname "$0")/../../../zig-out/bin/kova}")
out=$(mktemp -d "${TMPDIR:-/var/tmp}/kova-epoll.XXXXXXXX")
trap 'rm -rf "$out"' EXIT
cd "$out"
# The probe runner's cache, whose C objects the run's probes share; standalone, a private one.
export XDG_CACHE_HOME="${XDG_CACHE_HOME:-$out/cache}"
export CC=clang
clang -D_GNU_SOURCE -DKOVA_INTERNAL_IO_EPOLL -DKOVA_TRACE -O2 -iquote "$probe/../../../lib/runtime" \
    "$probe/accounting.c" -Wl,--wrap=clock_gettime,--wrap=pread -pthread -lm -o accounting
./accounting
printf '%s\n' 'PASS CPU accounting across private waits; scheduler delays and page faults stay silent; wall-time fallback'
timeout -k 2s 75s "$kova" build --out-dir=. "$fixture"
mv dev_io_worker_held dev
# The checking heap counts the runtime's allocations: remembering a reported site must not leak.
timeout -k 2s 75s "$kova" build --out-dir=. --internal-checked-heap "$fixture"
mv dev_io_worker_held heap
timeout -k 2s 75s "$kova" build --out-dir=. --sanitize "$fixture"
mv dev_io_worker_held asan
timeout -k 2s 75s "$kova" build --out-dir=. --sanitize=thread "$fixture"
mv dev_io_worker_held tsan
timeout -k 2s 75s "$kova" build --out-dir=. --release --sanitize "$fixture"
# The system-linked binaries retain local names for the symbol-table check.
readelf -Ws asan >dev.syms
readelf -Ws dev_io_worker_held >release.syms
grep -q ' kova_io_hold_watch$' dev.syms
if grep -Eq ' kova_io_(hold|held|task_site)' release.syms; then
    echo 'release contains I/O worker watchdog code or state' >&2
    exit 1
fi
timeout -k 2s 75s "$kova" build --out-dir=. --release "$fixture"
cp -R "$probe/blocked" .
# The worker count reaches a runtime compiled from source, not the install's object.
KOVA_INTERNAL_RUNTIME_SOURCE=1 CC='clang -DKOVA_INTERNAL_IO_WORKERS=1' timeout -k 2s 75s "$kova" build --out-dir=. ./blocked

export ASAN_OPTIONS=detect_leaks=1:halt_on_error=1
export UBSAN_OPTIONS=halt_on_error=1
export TSAN_OPTIONS=halt_on_error=1:atexit_sleep_ms=0:io_sync=0:exitcode=66
timeout -k 2s 100s python3 -B - "$fixture/expected-epoll.txt" <<'PY'
import fcntl
import os
from pathlib import Path
import select
import subprocess
import sys
import time

# A spin burns 300 ms of its worker's CPU time, however long a busy machine takes to give it:
# the bounds below only catch a hang.
# Automatic I/O selects its worker count from the inherited affinity.
cpus = sorted(os.sched_getaffinity(0))[:2]
assert len(cpus) == 2, 'the watchdog probe needs two available CPUs'
os.sched_setaffinity(0, cpus)
note, = (line[2:] + b"\n" for line in Path(sys.argv[1]).read_bytes().splitlines()
         if line.startswith(b"| note[io-thread-held]"))
for mode in ("dev", "heap", "asan", "tsan"):
    exe = f"./{mode}"
    with subprocess.Popen([exe, "spin"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0) as p:
        assert p.stdout.readline() == b"starting\n"
        assert select.select([p.stderr], [], [], 20)[0], "no live watchdog note"
        assert p.stderr.readline() == note
        assert not select.select([p.stdout], [], [], 0)[0], "note arrived after the work ended"
        assert p.communicate(timeout=20) == (b"done\n", b"") and p.returncode == 0
    p = subprocess.run([exe, "wait"], capture_output=True, timeout=5)
    assert (p.returncode, p.stdout, p.stderr) == (0, b"starting\ndone\n", b""), p
    print(f"PASS {mode} live hold once per spawn site across workers and pools; frequent parks stay silent")

# The worker isn't consuming CPU, but the inline C read prevents dispatch.
with subprocess.Popen(["./epoll_held_blocked"], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                      stderr=subprocess.PIPE, bufsize=0) as p:
    try:
        assert select.select([p.stderr], [], [], 4)[0], "no live watchdog note for a blocked worker"
        got = p.stderr.readline()
        assert got == note.replace(b"`work`", b"`block`").replace(b"main.kova:12:21", b"main.kova:7:9"), got
        assert p.communicate(b"X", timeout=4) == (b"done\n", b"") and p.returncode == 0
    finally:
        if p.poll() is None:
            p.kill()
print("PASS an inline C read is reported while still pending")

# Leave stderr full through both pool joins; a diagnostic must not prevent exit.
read_fd, write_fd = os.pipe()
try:
    size = fcntl.fcntl(write_fd, fcntl.F_GETPIPE_SZ)
    assert os.write(write_fd, b"x" * size) == size
    p = subprocess.run(["./dev", "spin"], stdout=subprocess.PIPE, stderr=write_fd, timeout=20)
    assert (p.returncode, p.stdout) == (0, b"starting\ndone\n"), p
finally:
    os.close(read_fd)
    os.close(write_fd)
print("PASS shutdown with a full stderr pipe")

def is_live(task):
    try:
        # stat field 9 is flags; field 3 starts after the parenthesized comm.
        fields = (task / "stat").read_text().rsplit(") ", 1)[1].split()
    except (FileNotFoundError, ProcessLookupError):
        return False
    return not (int(fields[6]) & 0x4)  # PF_EXITING


with subprocess.Popen(["./dev_io_worker_held", "spin"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0) as p:
    assert p.stdout.readline() == b"starting\n"
    tasks = Path(f"/proc/{p.pid}/task")
    peak = 0
    while p.poll() is None:
        # A joined worker can still have a /proc entry when the next pool opens.
        peak = max(peak, sum(is_live(task) for task in list(tasks.iterdir())))
        time.sleep(.01)
    assert peak == 2, f"expected only two I/O workers, saw {peak} threads"
    assert p.communicate(timeout=4) == (b"done\n", b"") and p.returncode == 0
print("PASS release has no watchdog symbol, thread or note")
PY
