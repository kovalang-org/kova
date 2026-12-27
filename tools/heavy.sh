#!/usr/bin/env bash
# The queue of a shared development host: one x86-64 Linux machine (12 logical CPUs, 30 GB) where many callers
# build, test and time at once. Only such a host uses it: it opts in with ~/.config/kova/shared-host
# (tools/shared_host.py), and then test.py fast, kova_at.py, facts_check.py and the benchmarks queue their commands
# here. Every other machine, CI's runners included, runs them directly (on Linux in a delegated cgroup scope); a
# test.py main or full run takes no token here for its own commands, on any machine (facts_check.py, which its facts
# lanes start, still queues its own). The timing tools (bench/bench.py, bench/baseline_pair.py, bench/core_llvm.py)
# time here; elsewhere only bench.py's --smoke and --headline run, directly. Its limits are fixed for that one machine:
# no other should opt in.
#
# From your worktree: tools/heavy.sh CLASS -- COMMAND [ARG...]
#   cases         whole-tree case sweeps (including dev check), case chunks, census and soundness
#                 (3 FIFO tokens shared with the legacy corpus class; up to 3 case workers per token)
#   build         optimised kova builds (1 FIFO token, separate from cases)
#   candidate     development builds of the compiler and its drivers (5 tokens, up to 10 with headroom)
#                 FIFO unless KOVA_LANDING=1 gets priority; any earlier candidate yields at most once.
#                 Budget for the linker too: a driver build alone can reach 1.8 GiB.
#   test          Debug builds, unit tests and scoped runs (unlimited unless held by --hold-tests)
#   measure       short benchmark timing on CPU 5 alongside cases/build/candidate (1 token, 10 min wall cap)
#   measure-quiet exclusive timing session on CPU 5 (2 h wall cap after admission)
#                 wrap the whole run; nested timing calls in its group reuse the slot
#   measure-quiet --hold-tests also excludes compatible test callers (1 min to drain,
#                 10 min timing cap). New work can still enter while draining.
#   status        list token holders (including quiet sessions) and waiters by PID
# Cases, build, candidate and test share a capped user slice, at nice +15 on CPUs 0-4,6-10.
# Timing uses the installed bench-mode helper if available. Set KOVA_BENCH_MODE=0
# to use affinity alone, =1 to require isolation, or =tight for the tighter split.
# Without a reachable user manager, only nice, affinity and the token limits apply.
# Nested commands of the same class share a slot, one at a time. A timing
# command must stay in the group covered by the enclosing timer.
# Ordinary tokens use python3 and Linux pidfds to keep ticket locks out of commands.
# Tests and --hold-tests inherit a shared or exclusive flock. Do not leave
# detached processes holding these fds after the command exits.
# Set KOVA_HEAVY_DIR to an absolute, private path on a local filesystem when testing directly.
# A test.py main or full run drops this override from its commands, so that what they queue shares the host's.
set -eu

usage() {
    echo 'usage: heavy.sh {cases|build|candidate|test|measure} -- command [args...] | heavy.sh measure-quiet [--hold-tests] -- command [args...] | heavy.sh status' >&2
    exit 2
}

class=${1-}
candidate_base=5
case $class in
    cases|corpus) class=cases; limit=3 ;;
    build) limit=1 ;;
    candidate) limit=10 ;;
    measure|measure-quiet) limit=1 ;;
    test|status) ;;
    *) usage ;;
esac
shift
# Gated commands crash on purpose: a core limit of exactly 1 byte (0 still pipes to systemd-coredump).
prlimit --pid $$ --core=1:1 2>/dev/null || :
hold_tests=0
if [[ $class == measure-quiet && ${1-} == --hold-tests ]]; then
    hold_tests=1
    shift
fi
if [[ $class == status ]]; then
    [[ $# == 0 ]] || usage
else
    [[ $# -ge 2 && $1 == -- ]] || usage
    shift
fi

shared_tmp=/var/tmp
dir=${KOVA_HEAVY_DIR-$shared_tmp/kova-heavy}
(umask 077; mkdir -- "$dir") 2>/dev/null || :
if [[ ! -d $dir || ! -O $dir || -L $dir ]]; then
    echo "heavy.sh: need a gate directory owned by this user: $dir" >&2
    exit 1
fi

quiet_lock=$dir/quiet.lock
quiet_fd=-1

# fdinfo identifies the lock on this open file description, not another
# holder of the inode. Environment scrubbing and setsid leave the fd intact.
inherited_quiet_lock() {
    local fd key id type advisory mode rest
    for fd in /proc/self/fd/*; do
        [[ $fd -ef $quiet_lock ]] || continue
        while read -r key id type advisory mode rest; do
            if [[ $key == lock: && $type == FLOCK ]]; then
                quiet_mode=$mode
                return
            fi
        done <"/proc/self/fdinfo/${fd##*/}"
    done
}

drain_timeout() {
    exec 9>&-
    echo 'heavy.sh: --hold-tests could not drain the queue within the admission deadline' >&2
    exit 124
}

# A burst can fill even the first five slots before any RSS is visible.
# Budget 2 GiB per driver (1.8 GiB peak), including the incoming one, on
# top of current usage. Leave 2 GiB both on the host and below MemoryMax.
# Missing readings leave only the ordinary five slots available.
candidate_headroom() {
    local fs=
    local slice=$fs/sys/fs/cgroup/user.slice/user-$UID.slice/user@$UID.service/kova.slice/kova-heavy.slice
    LC_ALL=C awk -v gib="$((2 * ($1 + 1)))" '
        NR == 1 && $1 ~ /^[0-9]+[.][0-9]+$/ { cpu = $1 < 12 }
        $1 == "MemAvailable:" { memory = $2 > gib * 1024 * 1024 }
        $1 == "full" && $2 ~ /^avg10=[0-9]+[.][0-9]+$/ { psi = substr($2, 7) + 0 < 5 }
        FILENAME ~ /memory[.]max$/ && $1 ~ /^[0-9]+$/ { cap = $1 }
        FILENAME ~ /memory[.]current$/ && $1 ~ /^[0-9]+$/ { slice = $1 + gib * 1024^3 < cap }
        END { exit !(cpu && memory && psi && slice) }
    ' "$fs/proc/loadavg" "$fs/proc/meminfo" "$fs/proc/pressure/memory" "$slice/memory.max" "$slice/memory.current"
}

# Subprocesses can lose both environment and fds. Record each ancestor's
# process group, including our own PID across exec.
lineage() {
    local pid=$$ stat parent group
    groups=()
    while (( pid > 1 )); do
        stat=$(<"/proc/$pid/stat") || break
        # The parenthesized name can itself contain spaces and ')'.
        read -r _ parent group _ <<< "${stat##*) }"
        groups[$pid]=$group
        pid=$parent
    done
}

# A PID can be reused before the watcher releases its lock. Check that
# the watcher with this exact ticket is still a child of the holder.
inside_holder() {
    local child current=${groups[$$]}
    [[ ${groups[$pid]-} ]] || return 1
    for child in $(<"/proc/$pid/task/$pid/children"); do
        [[ /proc/$child/fd/8 -ef $file ]] || continue
        # The timing group belongs to timeout (older callers) or is
        # started by the monitor. A detached caller has left its timer.
        if [[ $class == measure && $current != "${groups[$pid]}" &&
              " $(<"/proc/$child/task/$child/children") " != *" $current "* ]]; then
            echo 'heavy.sh: nested measurement left the timing process group' >&2
            exit 1
        fi
        return 0
    done
    return 1
}

# The short-lived queue mutex (fd 9) serializes ticket allocation and admission.
# A waiter holds its own ticket flock (fd 8). A holder hands it to a watcher.
# The next scan reaps any ticket whose flock is gone.
queue() {
    local mine= warned= listing= file ticket kind pid state last held blocked yielded
    local uptime deadline remaining priority=0 barrier marker candidates reserved
    if [[ $class == candidate && ${KOVA_LANDING-} == 1 ]]; then priority=1; fi
    local LC_ALL=C ticket_kind=$class
    local -a overtake
    # Old waiters recognize only the on-disk name "measure" as a barrier.
    # Keep that name for quiet (including old tickets) and use a new one for shared timing.
    case $class in
        cases) ticket_kind=corpus ;; # Share tickets with callers running an older checkout.
        measure) ticket_kind=measure-shared ;;
        measure-quiet) ticket_kind=measure ;;
    esac
    if (( hold_tests )); then
        read -r uptime _ </proc/uptime
        deadline=$((${uptime%.*} + 60))
    fi
    local -A groups sibling
    shopt -s nullglob
    while :; do
        nested= sibling=()
        if [[ -z $mine && $class != status && $class != measure-quiet ]]; then lineage; fi
        exec 9>>"$dir/queue.lock"
        if (( hold_tests )); then
            read -r uptime _ </proc/uptime
            remaining=$((deadline - ${uptime%.*}))
            (( remaining > 0 )) || drain_timeout
            flock -w "$remaining" -E 124 9 || { [[ $? != 124 ]] || drain_timeout; exit 1; }
        else
            flock 9
        fi
        last=0 held=0 blocked=0 yielded=0 barrier=0 overtake=() candidates=0 reserved=0
        if [[ $class == measure && -n $mine && -s $dir/$mine.$ticket_kind.$$.waiting ]]; then
            yielded=1
        fi
        for file in "$dir"/[0-9]*.*.*.*; do
            if flock -n -E 75 7 7<"$file"; then
                rm -- "$file"
                continue
            elif [[ $? != 75 ]]; then
                exit 1
            fi
            IFS=. read -r ticket kind pid state <<< "${file##*/}"
            case $kind in
                corpus) kind=cases ;;
                measure) kind=measure-quiet ;;
                measure-shared) kind=measure ;;
            esac
            if [[ $class == status ]]; then
                listing+="$state $kind pid=$pid"$'\n'
                continue
            fi
            if [[ -z $mine && $state == holding && $kind == "$class" && $class != measure-quiet ]]; then
                if inside_holder; then
                    nested=$ticket
                else
                    sibling[$ticket]=1
                fi
            fi
            # Count a slot once regardless of how many commands are on its stack.
            if [[ $ticket == "$last" ]]; then continue; fi
            last=$ticket
            # Drain extra slots for a pending optimized build. A legacy
            # four-worker pool also keeps the original five-slot budget.
            if [[ $class == candidate && $kind == build ]]; then
                reserved=1
            elif [[ $class == build && $kind == candidate && $state == holding ]]; then
                candidates=$((candidates + 1))
            elif [[ $state == holding && $kind == "$class" ]]; then
                if [[ $kind == candidate && -s $file ]]; then
                    reserved=1
                    held=$((held + 4))
                else
                    held=$((held + 1))
                fi
            elif [[ $class == candidate && $kind == candidate ]]; then
                # Only unmarked waiters can yield. A priority waiter, a waiter
                # already passed once, or an old pool reservation ends the run.
                # Older callers rename waiting tickets unchanged and count any nonempty
                # candidate holder as four slots. Keep marks outside their numeric glob.
                marker=$dir/mark-${file##*/}
                if [[ -z $mine || $ticket < $mine ]]; then
                    if (( priority )) && [[ ! -s $file && ! -e $marker ]]; then
                        overtake+=("$marker")
                    else
                        blocked=1
                    fi
                elif (( !barrier )) && [[ -s $file || -e $marker ]]; then
                    # From our own ticket onward, yield only to the first
                    # marked waiter, and never across a quiet request.
                    barrier=1
                    if [[ $ticket != "$mine" && -e $marker && $(<"$marker") == priority ]]; then blocked=1; fi
                fi
            elif [[ $state == waiting && $class == measure-quiet && $kind == measure ]]; then
                # A quiet admission can overtake an older shared waiter only once.
                if [[ -z $mine || $ticket < $mine ]]; then
                    if [[ -s $file ]]; then
                        blocked=1
                    else
                        overtake+=("$file")
                    fi
                fi
            elif [[ $kind == "$class" || $kind == measure-quiet || $class == measure-quiet ]]; then
                if [[ $kind == measure-quiet ]]; then barrier=1; fi
                if [[ $state == holding || -z $mine || $ticket < $mine ||
                      ( $class == measure && $kind == measure-quiet && $yielded == 0 ) ]]; then
                    blocked=1
                fi
            fi
        done
        # Never queue behind a request that needs this slot to drain.
        # A sibling waits here, without a queue position. Each borrower
        # keeps the number alive with its own pidfd even if the parent exits.
        # Older readers count both tickets conservatively.
        if [[ -n $nested && ! ${sibling[$nested]-} ]]; then
            holding_ticket=$dir/$nested.$ticket_kind.$$.holding
            if [[ -e $holding_ticket ]]; then
                exec 9>&-  # Same PID across exec: the watcher is already running.
            else
                exec 8>"$holding_ticket"
                flock 8
                exec 9>&-
                watch_holder
            fi
            return
        fi
        # Older callers can admit or reap a marked waiter without removing its mark.
        for marker in "$dir"/mark-*.candidate.*.waiting; do
            [[ -e $dir/${marker##*/mark-} ]] || rm -- "$marker"
        done
        if [[ $class == status ]]; then
            exec 9>&-
            printf '%s' "$listing"
            exit 0
        fi
        # Every extra holder is an ordinary empty ticket. Older callers
        # count it too and cannot admit anything until below five again.
        if [[ -n $nested ]] || (( held >= limit || candidates > candidate_base )); then blocked=1; fi
        if [[ $class == candidate ]] && (( !blocked && held >= candidate_base )); then
            if (( reserved )) || ! candidate_headroom "$((held + 1))"; then blocked=1; fi
        fi
        if (( hold_tests && !blocked )); then
            read -r uptime _ </proc/uptime
            (( ${uptime%.*} < deadline )) || drain_timeout
            # Take the exclusive flock and publish the quiet ticket together.
            # Waiting with either held could block work the other is draining.
            flock -xn -E 75 "$quiet_fd" || { [[ $? == 75 ]] || exit 1; blocked=1; }
        fi
        if [[ -z $mine && -z $nested ]] && (( !hold_tests || !blocked )); then
            printf -v mine '%016d' "$((10#$last + 1))"
            exec 8>"$dir/$mine.$ticket_kind.$$.waiting"
            flock 8
            if (( priority && blocked )); then echo priority >"$dir/mark-$mine.$ticket_kind.$$.waiting"; fi
        fi
        if (( !blocked )); then
            # Record each yield before admission, under the mutex.
            # If this process dies here, favour the waiting shared work.
            for file in "${overtake[@]}"; do
                printf 'yielded\n' >"$file"
            done
            holding_ticket=$dir/$mine.$ticket_kind.$$.holding
            mv -- "$dir/$mine.$ticket_kind.$$.waiting" "$holding_ticket"
            exec 9>&-
            return
        fi
        exec 9>&-
        if [[ -z $warned ]]; then
            queue_event 1
            if (( hold_tests )); then
                echo 'waiting for measure-quiet --hold-tests admission' >&2
            elif [[ -n $nested ]]; then
                echo "waiting for nested $class token" >&2
            else
                printf 'waiting for %s token\n' "$class" >&2
            fi
            warned=1
        fi
        sleep 0.2 8>&-
    done
}

# The watcher alone keeps fd 8 after admission. Its pidfd follows this PID
# through exec and becomes readable even on SIGKILL, without waiting for reap.
# The command can't drop the lock or leak it to a long-lived child.
watch_holder() {
    if ! IFS= read -r _ < <(exec python3 -I -c '
import os, select, sys

owner = int(sys.argv[1])
watch = os.pidfd_open(owner)
if os.getppid() != owner:
    sys.exit(1)
os.setsid()
for fd in map(int, os.listdir("/proc/self/fd")):
    if fd not in (1, 8, watch):
        try:
            os.close(fd)
        except OSError:
            pass  # The directory fd from listdir is already closed.
poll = select.poll()
poll.register(watch, select.POLLIN)
os.write(1, b"ready\n")
os.close(1)
poll.poll()
' "$$"); then
        echo 'heavy.sh: could not watch the token holder with a pidfd' >&2
        exit 1
    fi
    exec 8>&-
}

bench_helper=/usr/local/sbin/kova-bench-mode
bench=
bench_probe() {
    local status
    case ${KOVA_BENCH_MODE-auto} in
        0) return ;;
        auto|1|tight) ;;
        *) echo 'heavy.sh: KOVA_BENCH_MODE must be auto, 0, 1 or tight' >&2; exit 2 ;;
    esac
    if status=$(sudo -n -- "$bench_helper" status 2>/dev/null); then
        case $status in
            'lease-v1 off') bench=$bench_helper; return ;;
            off) ;;  # Never activate an old helper that does not run a lease.
            *) echo "heavy.sh: bench mode is $status; recover with sudo -n $bench_helper off if no timing is running" >&2
               exit 1 ;;
        esac
    fi
    if [[ ${KOVA_BENCH_MODE-auto} != auto ]]; then
        echo 'heavy.sh: bench mode required but the sudo helper is unavailable' >&2
        exit 1
    elif mkdir -- "$dir/bench-mode-unavailable" 2>/dev/null; then
        echo 'heavy.sh: bench mode unavailable; timing with CPU affinity only' >&2
    fi
}

# The monitor retires the timing group and restores the host before releasing
# admission. With --hold-tests the command also inherits both locks.
timing_session() {
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    local -a prefix=()
    # Under isolation the monitor stays OUTSIDE the scope on the other CPUs.
    if [[ -z $bench ]]; then prefix=(taskset -c -- 5); fi
    "${prefix[@]}" python3 -I -c '
import math, os, re, select, signal, socket, subprocess, sys, time

owner = int(sys.argv[1])
quiet_fd = int(sys.argv[3])
quiet = sys.argv[4] == "measure-quiet"
helper = sys.argv[5]
hold_tests = quiet_fd >= 0
cap_seconds = 10 * 60 if hold_tests or not quiet else 2 * 60 * 60
watch = os.pidfd_open(owner)
if os.getppid() != owner:
    sys.exit(1)
os.setsid()
poll = select.poll()
poll.register(watch, select.POLLIN)
# Keep the group leader waitable even if the caller ignored SIGCHLD.
signal.signal(signal.SIGCHLD, signal.SIG_DFL)
# Preserve caller fds. Ordinary quiet commands do not inherit their ticket.
os.set_inheritable(8, hold_tests)
argv = sys.argv[6:]
if hold_tests or not quiet:
    # The timer is the timing group leader, even if the monitor dies.
    argv = ["timeout", "--signal=KILL", str(cap_seconds), *argv]
if quiet:
    argv = ["bash", "-c", "export KOVA_HEAVY_QUIET=$KOVA_HEAVY_DIR:$$; exec \"$@\"", "heavy.sh", *argv]
env = dict(os.environ, KOVA_HEAVY_DIR=sys.argv[2])
cmd = None
lease = None
accepted = False
expired = at_deadline = False
status = 1
restored = True

def request_lease():
    global lease, accepted
    mode = os.environ.get("KOVA_BENCH_MODE", "auto")
    args = ["sudo", "-n", "--", helper, "on", str(cmd.pid)]
    if mode == "tight":
        args.append("tight")
    try:
        lease = subprocess.Popen(args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
    except OSError:
        pass  # sudo could not be executed after the probe
    if lease is not None:
        with lease.stdout:
            first = lease.stdout.readline().strip()
            accepted = bool(first)
            if first == b"accepted":
                ready = lease.stdout.readline().strip()
                if re.fullmatch(rb"ready (-|kova-bench-[a-f0-9]{32}\.scope)", ready):
                    return b"g " + ready[6:] + b"\n"
        lease.wait()
    if accepted or mode != "auto":
        raise RuntimeError("could not enable bench mode; nothing timed")
    try:
        os.mkdir(os.path.join(sys.argv[2], "bench-mode-unavailable"))
    except FileExistsError:
        pass
    else:
        print("heavy.sh: bench mode unavailable; timing with CPU affinity only", file=sys.stderr)
    return None

try:
    decision = None
    if helper:
        # Park a dedicated unprivileged process until the helper moves it into
        # the system scope. Do not pass the benchmark command or env to sudo.
        parked = r"""
import os, socket, sys
from pathlib import Path
with socket.socket(fileno=int(sys.argv[1])) as gate, gate.makefile("rb") as reply:
    gate.sendall(b"r")
    decision = reply.readline().decode().split()
if not decision:
    sys.exit(1)
if decision[0] == "g" and decision[1] != "-":
    name = decision[1]
    if Path("/proc/self/cgroup").read_text().strip() != f"0::/{name}":
        sys.exit("heavy.sh: worker did not enter the timing scope")
    # Move out of the scope root before enabling the delegated memory controller.
    scope = Path("/sys/fs/cgroup") / name
    runner = scope / "runner"
    runner.mkdir()
    (runner / "cgroup.procs").write_text("0\n")
    (scope / "cgroup.subtree_control").write_text("+memory\n")
os.execvp("taskset", ["taskset", "-c", "--", "5", *sys.argv[2:]])
"""
        gate, child = socket.socketpair()
        with gate, child:
            child.set_inheritable(True)
            cmd = subprocess.Popen(
                ["setpriv", "--no-new-privs", sys.executable, "-I", "-c", parked, str(child.fileno()), *argv],
                start_new_session=True, close_fds=False, env=env,
            )
            child.close()
            gate.settimeout(10)
            if gate.recv(1) != b"r":
                raise RuntimeError("bench worker did not start")
            decision = request_lease()
            if poll.poll(0):
                raise RuntimeError("bench session was cancelled before timing began")
            if decision is not None:
                # Start the monitor deadline before the worker can start its
                # own timer; otherwise its group kill can look like a failure.
                deadline = time.monotonic() + cap_seconds
                gate.sendall(decision)
        if decision is None:
            # Let the parked worker exit without exec. Fall back without its
            # no-new-privs restriction and with the original CPU affinity.
            cmd.wait(timeout=5)
            cmd = None
            argv = ["taskset", "-c", "--", "5", *argv]
    if decision is None:
        deadline = time.monotonic() + cap_seconds
        cmd = subprocess.Popen(argv, start_new_session=True, close_fds=False, env=env)
    # Do not keep the command pipes open in the monitor. Keep stderr for the cap.
    for fd in map(int, os.listdir("/proc/self/fd")):
        if fd not in (2, 8, watch, quiet_fd):
            try:
                os.close(fd)
            except OSError:
                pass  # The directory fd from listdir is already closed.
    poll.register(os.pidfd_open(cmd.pid), select.POLLIN)
    if accepted:
        poll.register(os.pidfd_open(lease.pid), select.POLLIN)
    expired = not poll.poll(max(0, math.ceil((deadline - time.monotonic()) * 1000)))
    at_deadline = time.monotonic() >= deadline
except (OSError, RuntimeError) as error:
    sys.exit(f"heavy.sh: {error}")
finally:
    if cmd is not None:
        # Do not reap the group leader until after killpg: its PID cannot be reused.
        try:
            os.killpg(cmd.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            status = cmd.wait(timeout=5)
        except subprocess.TimeoutExpired:
            # Stop waiting; an opt-in command keeps its locks until it dies.
            status = -signal.SIGKILL
        if accepted:
            # The privileged lease independently sees the worker or supervisor
            # die. Reap it before releasing admission, including on timeout.
            restored = lease.wait() == 0
            if not restored:
                print(f"heavy.sh: check bench mode with sudo -n {helper} status; recover with off if stale", file=sys.stderr)
# Do not pin admission while writing a diagnostic to a blocked pipe.
os.close(8)
if hold_tests:
    os.close(quiet_fd)
if not restored:
    sys.exit(1)
# If timeout hit before the monitor woke, its group kill included itself.
if expired or (at_deadline and status == -signal.SIGKILL):
    cap = "10-minute" if hold_tests or not quiet else "2-hour"
    print(f"heavy.sh: timing session exceeded its {cap} wall cap", file=sys.stderr)
    sys.exit(124)
sys.exit(status if status >= 0 else 128 - status)
' "$$" "$dir" "$quiet_fd" "$class" "$bench" "$@" 0<&0 &
    local monitor=$!
    exec 8>&-
    if (( hold_tests )); then exec {quiet_fd}>&-; fi
    wait "$monitor"
}

user_manager() {
    systemctl --user show-environment >/dev/null 2>&1 && return 0
    local runtime=/run/user/$(id -u) bus
    bus=unix:path=$runtime/bus
    [[ -S $runtime/bus ]] || return 1
    XDG_RUNTIME_DIR=$runtime DBUS_SESSION_BUS_ADDRESS=$bus \
        systemctl --user show-environment >/dev/null 2>&1 || return 1
    export XDG_RUNTIME_DIR=$runtime DBUS_SESSION_BUS_ADDRESS=$bus
}

install_slice() {
    local caps
    caps=$(systemctl --user show "$slice" -p CPUWeight -p CPUQuotaPerSecUSec -p MemoryHigh -p MemoryMax) || return 1
    caps=$'\n'$caps$'\n'
    if [[ $caps != *$'\nCPUWeight=10\n'* || $caps != *$'\nCPUQuotaPerSecUSec=9s\n'* ||
          $caps != *$'\nMemoryHigh=21474836480\n'* || $caps != *$'\nMemoryMax=25769803776\n'* ]]; then
        systemctl --user set-property --runtime "$slice" CPUQuota=900% CPUWeight=10 MemoryHigh=20G MemoryMax=24G
    fi
}

quiet_mode=
session=
if [[ $class != status ]]; then inherited_quiet_lock; fi
if [[ $class != test && $class != status ]]; then
    dir=$(realpath -- "$dir")
    session=${KOVA_HEAVY_QUIET-}
fi
if [[ $quiet_mode == WRITE || ( -n $session && ${session%:*} == "$dir" ) ]]; then
    # Plain quiet sessions retain the legacy in-group nesting rule.
    if [[ $quiet_mode != WRITE ]]; then
        read -r group < <(ps -o pgid= -p "$$")
        if [[ $session != "$dir:$group" ]]; then
            echo 'heavy.sh: nested gate call left the quiet session process group' >&2
            exit 1
        fi
        if (( hold_tests )); then
            echo 'heavy.sh: cannot add --hold-tests to a running quiet session' >&2
            exit 1
        fi
    fi
    case $class in
        measure-quiet) exec taskset -c -- 5 "$@" ;;
        # Keep the shared timing cap without starting a new process group.
        measure) exec taskset -c -- 5 timeout --foreground --verbose --signal=KILL 10m "$@" ;;
        *) echo "heavy.sh: cannot take a $class token inside a quiet session" >&2; exit 1 ;;
    esac
fi
if [[ $class == measure-quiet ]]; then
    if [[ $quiet_mode == READ ]] && (( hold_tests )); then
        echo 'heavy.sh: cannot start --hold-tests inside a test job' >&2
        exit 1
    fi
    token=${KOVA_HEAVY_TOKEN-}
    if [[ -n $token && ${token%/*} == "$dir" ]]; then
        # An outer command cannot wait for its own holding token to drain.
        # Ignore stale markers inherited by commands that outlive the token.
        if flock -n -E 75 7 2>/dev/null 7<"$token"; then
            :
        elif [[ $? == 75 ]]; then
            echo 'heavy.sh: cannot start a quiet session inside a held token' >&2
            exit 1
        fi
    fi
fi
waiting=0
queue_event() {
    local stamp
    if [[ -n ${KOVA_SELFHOST_QUEUE_LOG-} ]]; then
        read -r stamp _ </proc/uptime
        printf '%s %s\n' "$stamp" "$1" >>"$KOVA_SELFHOST_QUEUE_LOG"
        waiting=$((waiting + $1))
    fi
}
# Keep this inode in place. Do not unlink it on release: waiters may have it open.
if (( hold_tests )) || [[ $class == test && -z $quiet_mode ]]; then
    shopt -u varredir_close
    exec {quiet_fd}>>"$quiet_lock"
    if [[ $class == test ]]; then
        flock -sn -E 75 "$quiet_fd" || {
            [[ $? == 75 ]] || exit 1
            queue_event 1
            echo 'waiting for quiet session to release tests' >&2
            flock -s "$quiet_fd"
        }
    fi
fi
if [[ $class != test ]]; then
    queue
fi
if (( waiting )); then queue_event -1; fi
if [[ $class != test ]]; then
    if [[ $class != measure-quiet ]]; then export KOVA_HEAVY_TOKEN=$holding_ticket; fi
    if [[ -n $nested ]]; then exec "$@"; fi
    if [[ $class == measure || $class == measure-quiet ]]; then
        # Retire the group even without isolation: a nested measurement
        # must not outlive the command that started its timer.
        bench_probe
        timing_session "$@"
        exit
    fi
    watch_holder
fi

slice=kova-heavy.slice
if user_manager; then
    # Serialize the check and install, separately from ticket admission.
    exec 7>>"$dir/slice.lock"
    flock 7
    if install_slice 7>&-; then
        exec 7>&-
        exec systemd-run --user --scope --quiet --expand-environment=no --property=Delegate=yes --slice="$slice" -- \
            nice -n 15 taskset -c -- 0-4,6-10 "$@"
    elif user_manager 7>&-; then
        exit 1  # The manager is up but couldn't configure the caps; don't run uncapped.
    fi
    exec 7>&-
fi

echo 'heavy.sh: warning: no reachable systemd user manager; CPU and memory slice caps disabled' >&2
exec nice -n 15 taskset -c -- 0-4,6-10 "$@"
