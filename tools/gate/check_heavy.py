#!/usr/bin/env python3
"""Linux host-gate integration checks using a disposable, private queue."""

from contextlib import ExitStack
import fcntl
import os
from pathlib import Path
import shlex
import shutil
import subprocess as sp
from tempfile import TemporaryDirectory, TemporaryFile
import time


HEAVY = Path(__file__).resolve().parents[1] / 'heavy.sh'
# Seconds until a state that doesn't come is a failure: every process here shares one CPU, with the machine's other work.
PATIENCE = 60
# A holder waits for its file longer than the whole check takes: one that gives up early frees the token others wait for.
WAIT = 'for ((i=0; i<30000; ++i)); do [[ -e "$1" ]] && break; sleep .02; done; [[ -e "$1" ]]\n'
MARK = 'echo "$1" >> order'
# Outlives PATIENCE, so a child that isn't killed is seen.
HANG = 'sleep 600 & printf "%s %s\\n" "$$" "$!" > child; wait'


def private_tools(root):
    # Never inspect or change the live slice, or schedule probes on the live timing CPU.
    def tool(name, script):
        path = root / name
        path.write_text('#!/usr/bin/env bash\nset -eu\n' + script + '\n')
        path.chmod(0o700)

    tool('systemctl', '''
        case "$*" in
            '--user show-environment') ;;
            '--user show kova-heavy.slice -p CPUWeight -p CPUQuotaPerSecUSec -p MemoryHigh -p MemoryMax') ;;
            '--user set-property --runtime kova-heavy.slice CPUQuota=900% CPUWeight=10 MemoryHigh=20G MemoryMax=24G') ;;
            *) exit 2 ;;
        esac
    ''')
    tool('systemd-run', '''
        expected=(--user --scope --quiet --expand-environment=no --property=Delegate=yes --slice=kova-heavy.slice --)
        for arg in "${expected[@]}"; do [[ $arg == "$1" ]]; shift; done
        exec "$@"
    ''')
    taskset = shlex.quote(shutil.which('taskset'))
    cpu = min(os.sched_getaffinity(0) - {5})
    tool('taskset', f'''
        [[ $1 == -c && $2 == -- ]]
        case $3 in
            5|0-4,6-10) ;;
            *) exit 2 ;;
        esac
        shift 3
        exec {taskset} -c -- {cpu} "$@"
    ''')
    return cpu


def eventually(condition):
    deadline = time.monotonic() + PATIENCE
    while not condition():
        assert time.monotonic() < deadline, 'timed out waiting for gate state'
        time.sleep(.02)


def stop(proc):
    if proc.poll() is None:
        proc.kill()
    proc.wait(timeout=PATIENCE)


def check(root, children):
    cpu = private_tools(root)
    env = dict(os.environ, KOVA_HEAVY_DIR=str(root / 'queue'), KOVA_BENCH_MODE='0', PATH=f'{root}:{os.environ["PATH"]}')
    for var in ('KOVA_HEAVY_QUIET', 'KOVA_HEAVY_TOKEN', 'KOVA_SELFHOST_QUEUE_LOG', 'KOVA_LANDING'):
        env.pop(var, None)

    def start(kind, script, *args, gate=HEAVY, hold_tests=False, **kwargs):
        options = ['--hold-tests'] if hold_tests else []
        proc = sp.Popen([gate, kind, *options, '--', 'bash', '-ec', script, 'probe', *args],
                        cwd=root, env=env, **kwargs)
        children.callback(stop, proc)
        return proc

    def waiting(kind, script, *args, **kwargs):
        expected = (b'waiting for measure-quiet --hold-tests admission' if kind == 'measure-quiet'
                    else b'waiting for quiet session to release tests')
        with TemporaryFile(dir=root) as err:
            proc = start(kind, script, *args, stderr=err, **kwargs)
            eventually(lambda: expected in os.pread(err.fileno(), 4096, 0))
        return proc

    # A holder may still be on its way out when its command returns: wait with `eventually` for an empty list.
    def status():
        return sp.check_output([HEAVY, 'status'], cwd=root, env=env, timeout=PATIENCE, text=True).splitlines()

    def see(state, kind, proc):
        eventually(lambda: f'{state} {kind} pid={proc.pid}' in status())

    def order():
        return (root / 'order').read_text().splitlines()

    # Fresh boot, including a login-shell invocation.
    assert not (root / 'queue').exists()
    check_slice = f'''[[ $(awk '/Cpus_allowed_list/ {{print $2}}' /proc/self/status) == {cpu} ]]
                     [[ $(nice) -ge 15 ]]'''
    sp.run(['bash', '-lc', 'export PATH=$1; shift; exec "$@"', 'login', env['PATH'], HEAVY,
            'test', '--', 'bash', '-ec', check_slice], cwd=root, env=env, timeout=PATIENCE, check=True)
    eventually(lambda: not status())

    # A test nested under a build must not hide the build from a plain quiet request.
    nested = start('build', 'exec "$1" test -- "$1" measure-quiet -- true', HEAVY)
    assert nested.wait(timeout=PATIENCE) == 1
    eventually(lambda: not status())
    nested = start('test', 'exec "$1" measure-quiet -- true', HEAVY)
    assert nested.wait(timeout=PATIENCE) == 0
    eventually(lambda: not status())

    # Use real tickets and deterministic /proc readings without a live override.
    probe_gate = root / 'pressure.sh'
    script = HEAVY.read_text()
    probe_gate.write_text(script.replace('local fs=\n', 'local fs=.\n'))
    probe_gate.chmod(0o700)
    procfs = root / 'proc'
    (procfs / 'pressure').mkdir(parents=True)

    uid = os.getuid()
    usage = root / f'sys/fs/cgroup/user.slice/user-{uid}.slice/user@{uid}.service/kova.slice/kova-heavy.slice'
    usage.mkdir(parents=True)

    def readings(gib=24, load='6.00', stalls='1.80', used=1, cap=24):
        (usage / 'memory.max').write_text(f'{cap * 1024**3}\n')
        (usage / 'memory.current').write_text(f'{used * 1024**3}\n')
        (procfs / 'meminfo').write_text(f'MemTotal: 32000000 kB\nMemAvailable: {gib * 1024**2} kB\n')
        (procfs / 'loadavg').write_text(f'{load} 2.50 3.00 1/123 456\n')
        (procfs / 'pressure/memory').write_text(f'some avg10=10.00\nfull avg10={stalls} avg60=1.00\n')

    previous = env.get('KOVA_HEAVY_PREVIOUS', HEAVY)
    # The quiet waiter needs the outer candidate to finish. Neither a child
    # nor an exec with a clean environment can wait behind it for another slot.
    outer = start('candidate', WAIT + r'''
        "$2" candidate -- env -i PATH="$PATH" KOVA_HEAVY_DIR="$KOVA_HEAVY_DIR" true
        exec env -i PATH="$PATH" KOVA_HEAVY_DIR="$KOVA_HEAVY_DIR" "$2" candidate -- \
            bash -ec '[[ $KOVA_HEAVY_TOKEN == "$1" ]]' probe "$KOVA_HEAVY_TOKEN"
    ''', 'start-nested', HEAVY, gate=previous)
    see('holding', 'candidate', outer)
    quiet = start('measure-quiet', 'true', gate=previous)
    see('waiting', 'measure-quiet', quiet)
    (root / 'start-nested').touch()
    assert outer.wait(timeout=PATIENCE) == 0
    assert quiet.wait(timeout=PATIENCE) == 0
    eventually(lambda: not status())

    # A second child waits for the first even if it starts a new session.
    # The second then outlives the parent: an older caller must still wait.
    with TemporaryFile(dir=root) as log:
        outer = start('build', '''
            "$1" build -- bash -ec "$2" probe end-first first-running &
            first=$!
            while [[ ! -e first-running ]]; do sleep .02; done
            setsid "$1" build -- bash -ec "$2" probe end-second second-running &
            wait "$first"
            while [[ ! -e second-running ]]; do sleep .02; done
        ''', HEAVY, 'touch "$2"; ' + WAIT, stderr=log)
        eventually(lambda: b'waiting for nested build' in os.pread(log.fileno(), 4096, 0))
        assert not (root / 'second-running').exists()
        (root / 'end-first').touch()
        assert outer.wait(timeout=PATIENCE) == 0
        waiter = start('build', 'true', gate=previous)
        see('waiting', 'build', waiter)
        (root / 'end-second').touch()
        assert waiter.wait(timeout=PATIENCE) == 0
        eventually(lambda: not status())

    # A locked ticket bearing an ancestor's PID alone is not proof of nesting.
    stale = root / 'queue' / f'0000000000000900.build.{os.getpid()}.holding'
    with stale.open('w') as ticket:
        fcntl.flock(ticket, fcntl.LOCK_EX)
        waiter = start('build', 'true')
        see('waiting', 'build', waiter)
    assert waiter.wait(timeout=PATIENCE) == 0
    eventually(lambda: not status())

    readings()
    if previous != HEAVY and '|receipts|' in Path(previous).read_text():
        # Even with headroom and no build, a legacy pool leaves just one slot.
        legacy = start('receipts', 'exec sleep 600', gate=previous)
        see('holding', 'candidate', legacy)
        single = start('candidate', 'exec sleep 600', gate=probe_gate)
        see('holding', 'candidate', single)
        blocked = start('candidate', 'true', gate=probe_gate)
        see('waiting', 'candidate', blocked)
        stop(legacy)
        assert blocked.wait(timeout=PATIENCE) == 0
        stop(single)
        eventually(lambda: not status())
    base = [start('candidate', 'exec sleep 600', gate=previous) for _ in range(5)]
    for proc in base:
        see('holding', 'candidate', proc)
    for pressure in (dict(gib=14), dict(used=10), dict(load='12.00'), dict(stalls='5.00')):
        readings(**pressure)
        blocked = start('candidate', 'true', gate=probe_gate)
        see('waiting', 'candidate', blocked)
        stop(blocked)
    readings(gib=16)
    extra = start('candidate', 'exec sleep 600', gate=probe_gate)
    see('holding', 'candidate', extra)
    # The next caller must budget for the sixth even before its RSS grows.
    seventh = start('candidate', 'exec sleep 600', gate=probe_gate)
    see('waiting', 'candidate', seventh)
    readings()
    see('holding', 'candidate', seventh)
    burst = [extra, seventh] + [start('candidate', 'exec sleep 600', gate=probe_gate) for _ in range(3)]
    for proc in burst:
        see('holding', 'candidate', proc)
    # Even if both host and slice could fit an eleventh, the ceiling wins.
    readings(gib=28, cap=28)
    eleventh = start('candidate', 'true', gate=probe_gate)
    see('waiting', 'candidate', eleventh)
    stop(eleventh)
    if previous != HEAVY:
        # Old callers must see the extra holders, even after the original
        # five have left, and resume once fewer than five remain.
        for proc in base:
            stop(proc)
        old = start('candidate', 'exec sleep 600', gate=previous)
        see('waiting', 'candidate', old)
        stop(burst.pop())
        see('holding', 'candidate', old)
        base = [old, *burst]
        burst = [start('candidate', 'exec sleep 600', gate=probe_gate)]
        see('holding', 'candidate', burst[0])
    for proc in burst[1:]:
        stop(proc)
    build = start('build', 'exec sleep 600')
    see('waiting', 'build', build)
    # Six candidates: room for another, except that the build needs to drain.
    blocked = start('candidate', 'true', gate=probe_gate)
    see('waiting', 'candidate', blocked)
    stop(blocked)
    stop(burst[0])
    see('holding', 'build', build)
    for proc in [build, *base]:
        stop(proc)
    eventually(lambda: not status())
    print('candidate headroom respects pressure, outstanding allocations, ceiling and build drain: OK')

    # A nested measurement runs under the existing timer, not behind itself.
    running = start('measure', WAIT + '''
        if setsid --wait "$2" measure -- true; then exit 47; fi
        exec "$2" measure -- true
    ''', 'drain-measure', HEAVY)
    see('holding', 'measure', running)
    # An older caller and a new one must share the same queue.
    cases = start('corpus', WAIT, 'drain-cases')
    see('holding', 'cases', cases)
    build = start('build', '''
        if "$1" measure-quiet -- true; then exit 42; fi
        touch nested-refused
        shift
    ''' + WAIT, HEAVY, 'drain-build')
    see('holding', 'build', build)
    second = start('build', 'true')
    see('waiting', 'build', second)
    stop(second)
    # Candidates have their own five slots even with cases and a build running.
    candidates = [start('candidate', check_slice + '\n' + WAIT, 'drain-candidates') for _ in range(5)]
    for proc in candidates:
        see('holding', 'candidate', proc)
    sixth = start('candidate', WAIT, 'drain-sixth', gate=probe_gate)
    see('waiting', 'candidate', sixth)
    (root / 'drain-candidates').touch()
    for proc in candidates:
        assert proc.wait(timeout=PATIENCE) == 0
    see('holding', 'candidate', sixth)
    # Four blocking builds queue independently: one free slot lets one start,
    # and each additional slot lets another.
    fillers = [start('candidate', WAIT, f'fill-{i}') for i in range(3)]
    for proc in fillers:
        see('holding', 'candidate', proc)
    builds = []
    for i in range(4):
        builds.append(start('candidate', f'touch started-{i}\n' + WAIT, f'finish-{i}'))
        see('waiting' if i else 'holding', 'candidate', builds[i])

    def full(waiters):
        lines = status()
        held = sum(line.startswith('holding candidate ') for line in lines)
        assert held <= 5, lines
        return held == 5 and sum(line.startswith('waiting candidate ') for line in lines) == waiters

    # Two final checks arrive behind three waiting builds. The first takes
    # the next free slot; the second must let every bypassed worker through.
    eventually(lambda: full(3) and len(list(root.glob('started-*'))) == 1)
    # Set KOVA_HEAVY_PREVIOUS to an older heavy.sh to exercise both versions
    # on one queue. It renames a waiter unchanged and charges any nonempty
    # candidate holder four slots. Check that wire format on every run.
    ordinary = start('candidate', WAIT, 'finish-ordinary', gate=previous)
    see('waiting', 'candidate', ordinary)
    env['KOVA_LANDING'] = '1'
    cancelled = start('candidate', 'true')
    see('waiting', 'candidate', cancelled)
    stop(cancelled)
    first = start('candidate', 'exec sleep 600')
    see('waiting', 'candidate', first)
    later = start('candidate', WAIT, 'finish-later')
    see('waiting', 'candidate', later)
    del env['KOVA_LANDING']
    (root / 'fill-0').touch()
    assert fillers[0].wait(timeout=PATIENCE) == 0
    see('holding', 'candidate', first)
    assert full(5)
    for ticket in (root / 'queue').glob('[0-9]*.candidate.*.*'):
        assert not ticket.read_bytes(), ticket
    # Even SIGKILL releases the slot, without undoing the bypass.
    first.kill()
    assert first.wait(timeout=PATIENCE) == -9
    for i in range(1, 4):
        eventually(lambda: full(5 - i) and len(list(root.glob('started-*'))) == i + 1)
        if i < 3:
            (root / f'fill-{i}').touch()
            assert fillers[i].wait(timeout=PATIENCE) == 0
    see('waiting', 'candidate', later)
    # The first finished build frees its own slot even with three still busy.
    (root / 'finish-0').touch()
    see('holding', 'candidate', ordinary)
    (root / 'finish-1').touch()
    see('holding', 'candidate', later)
    # An older caller must still see the fifth slot beside the bypassed holder.
    probe = start('candidate', 'true', gate=previous)
    see('waiting', 'candidate', probe)
    (root / 'finish-2').touch()
    assert probe.wait(timeout=PATIENCE) == 0
    (root / 'finish-ordinary').touch()
    assert ordinary.wait(timeout=PATIENCE) == 0
    (root / 'finish-3').touch()
    for proc in builds:
        assert proc.wait(timeout=PATIENCE) == 0
    (root / 'finish-later').touch()
    assert later.wait(timeout=PATIENCE) == 0
    eventually(lambda: sum(line.startswith('holding candidate ') for line in status()) == 1)
    assert not list((root / 'queue').glob('mark-*'))
    earlier = start('measure', MARK, 'earlier-measure')
    see('waiting', 'measure', earlier)
    another = start('measure', MARK, 'another-measure')
    see('waiting', 'measure', another)
    quiet = start('measure-quiet', '''
        cd queue  # Reuse the session even when the command changes directory.
        "$1" measure-quiet -- bash -c 'echo first >> ../order'
        touch ../first-done
        for class in build cases candidate; do
            if "$1" "$class" -- true; then exit 42; fi
        done
        if setsid --wait "$1" measure-quiet -- true; then exit 43; fi
        "$1" test -- true
        until [[ -e ../second ]]; do sleep .02; done
        "$1" measure -- bash -ec 'read -r group < <(ps -o pgid= -p "$$");
            [[ $KOVA_HEAVY_QUIET == *":$group" ]]; echo second >> ../order'
    ''', HEAVY)
    see('waiting', 'measure-quiet', quiet)
    queued_quiet = start('measure-quiet', MARK, 'queued-quiet')
    see('waiting', 'measure-quiet', queued_quiet)
    (root / 'drain-measure').touch()
    assert running.wait(timeout=PATIENCE) == 0
    see('waiting', 'measure-quiet', quiet)
    (root / 'drain-cases').touch()
    assert cases.wait(timeout=PATIENCE) == 0
    see('waiting', 'measure-quiet', quiet)
    assert (root / 'nested-refused').exists()
    (root / 'drain-build').touch()
    assert build.wait(timeout=PATIENCE) == 0
    see('waiting', 'measure-quiet', quiet)
    (root / 'drain-sixth').touch()
    assert sixth.wait(timeout=PATIENCE) == 0
    eventually((root / 'first-done').exists)
    see('holding', 'measure-quiet', quiet)
    waiters = {'measure': 'later-measure', 'cases': 'cases', 'build': 'build', 'candidate': 'candidate'}
    later = []
    for kind, marker in waiters.items():
        proc = start(kind, MARK, marker)
        see('waiting', kind, proc)
        if kind == 'cases':
            # An older checkout must see this ticket under its original key.
            assert list((root / 'queue').glob(f'*.corpus.{proc.pid}.waiting'))
        later.append(proc)
    assert order() == ['first'], order()
    (root / 'second').touch()
    for proc in (quiet, earlier, another, queued_quiet, *later):
        assert proc.wait(timeout=PATIENCE) == 0, proc.args
    marks = order()
    assert marks[:5] == ['first', 'second', 'earlier-measure', 'another-measure', 'queued-quiet'], marks
    assert sorted(marks[5:]) == sorted(waiters.values()), marks
    print('quiet drains active holders, reuses admissions, and overtakes shared waiters only once: OK')

    # Preserve only the private queue path and tool stubs, not any session markers.
    clean_session = 'setsid --wait env -i PATH="$PATH" KOVA_HEAVY_DIR="$KOVA_HEAVY_DIR" '
    running_test = start('test', 'touch test-started\n' + WAIT + '''
        if "$2" measure-quiet --hold-tests -- true; then exit 44; fi
        "$2" measure -- true
    ''' + clean_session + '''"$2" test -- bash -ec '
        count=0
        for fd in /proc/self/fd/*; do
            if [[ $fd -ef $KOVA_HEAVY_DIR/quiet.lock ]]; then count=$((count + 1)); fi
        done
        [[ $count == 1 ]]
    '
    ''', 'try-nested', HEAVY)
    eventually((root / 'test-started').exists)
    plain = start('measure-quiet', '''
        if "$2" measure-quiet --hold-tests -- true; then exit 46; fi
    ''' + WAIT + clean_session + '"$2" test -- touch plain-child', 'drain-plain', HEAVY)
    see('holding', 'measure-quiet', plain)

    # Scoped tests may start alongside plain quiet timing. The child keeps
    # the shared lock even after the top-level test dies.
    other_test = start('test', '(' + WAIT + 'touch test-child-done) & touch child-started; wait', 'drain-test')
    eventually((root / 'child-started').exists)
    other_test.kill()
    assert other_test.wait(timeout=PATIENCE) == -9

    holding_tests = waiting('measure-quiet', '''
        if "$2" test -- true; then exit 47; fi
    ''' + clean_session + '"$2" measure-quiet --hold-tests -- true\n'
        + 'echo held >> order\n' + WAIT, 'release-tests', HEAVY, hold_tests=True)
    # No numeric ticket (legacy barrier) or exclusive flock until admission.
    assert not list((root / 'queue').glob(f'[0-9]*.*.{holding_tests.pid}.*'))
    assert start('test', MARK, 'test-during-drain').wait(timeout=PATIENCE) == 0
    (root / 'drain-plain').touch()
    assert plain.wait(timeout=PATIENCE) == 0
    assert (root / 'plain-child').exists()
    (root / 'try-nested').touch()
    assert running_test.wait(timeout=PATIENCE) == 0
    assert 'held' not in order()
    assert start('test', 'true').wait(timeout=PATIENCE) == 0
    (root / 'drain-test').touch()
    eventually((root / 'test-child-done').exists)
    eventually(lambda: 'held' in order())
    see('holding', 'measure-quiet', holding_tests)
    queue_log = root / 'queue.log'
    env['KOVA_SELFHOST_QUEUE_LOG'] = str(queue_log)
    queued_test = waiting('test', MARK, 'queued-test')
    del env['KOVA_SELFHOST_QUEUE_LOG']
    assert queue_log.read_text().split()[1:] == ['1']
    assert 'queued-test' not in order()
    (root / 'release-tests').touch()
    for proc in (holding_tests, queued_test):
        assert proc.wait(timeout=PATIENCE) == 0, proc.args
    assert queue_log.read_text().split()[1::2] == ['1', '-1']
    assert order()[-3:] == ['test-during-drain', 'held', 'queued-test'], order()
    eventually(lambda: not status())
    print('test and plain quiet dependencies, env -i + setsid nesting, and inherited shared/exclusive locks: OK')

    for hold_tests in (False, True):
        failed = start('measure-quiet', 'exit 37', hold_tests=hold_tests)
        assert failed.wait(timeout=PATIENCE) == 37
        eventually(lambda: not status())

    def child_pids():
        path = root / 'child'
        eventually(lambda: path.exists() and path.stat().st_size)
        pids = tuple(map(int, path.read_text().split()))
        path.unlink()
        return pids

    def stopped(pid):
        try:
            return Path(f'/proc/{pid}/stat').read_text().rsplit(')', 1)[1].split()[0] == 'Z'
        except FileNotFoundError:
            return True

    def kill_monitor(wrapper, command):
        # The command runs in the watchdog's group. Check both parent edges
        # before signaling the private wrapper's monitor.
        watchdog = os.getpgid(command)
        monitor, = Path(f'/proc/{wrapper.pid}/task/{wrapper.pid}/children').read_text().split()
        assert f'PPid:\t{monitor}\n' in Path(f'/proc/{watchdog}/status').read_text()
        os.kill(int(monitor), 9)
        assert wrapper.wait(timeout=PATIENCE) == 137

    with (root / 'extra').open('w') as fd:
        one_shot = start('measure-quiet', 'read -r input; echo "$input"; echo passed >&"$1"', str(fd.fileno()),
                         stdin=sp.PIPE, stdout=sp.PIPE, pass_fds=(fd.fileno(),))
        assert one_shot.communicate(b'one shot\n', timeout=PATIENCE)[0] == b'one shot\n'
        assert one_shot.returncode == 0
    assert (root / 'extra').read_text() == 'passed\n'

    # A killed worker does not end the session while its command is still running.
    kept = start('measure-quiet', '''
        sleep 30 & printf "%s %s\\n" "$$" "$!" > child
        wait "$!" || [[ $? == 137 ]]
        touch worker-reaped
    ''' + WAIT, 'finish')
    _, child = child_pids()
    os.kill(child, 9)
    eventually((root / 'worker-reaped').exists)
    see('holding', 'measure-quiet', kept)
    (root / 'finish').touch()
    assert kept.wait(timeout=PATIENCE) == 0

    for kill_owner in (True, False):
        killed = start('measure-quiet', HANG, hold_tests=kill_owner)
        leader, child = child_pids()
        kind = 'test' if kill_owner else 'measure'
        waiter = waiting(kind, 'sleep .05') if kill_owner else start(kind, 'sleep .05')
        if not kill_owner:
            see('waiting', kind, waiter)
        # A stale unlocked ticket must be reaped even if the recorded PID exists.
        stale = root / 'queue' / f'0000000000000900.measure.{os.getpid()}.holding'
        stale.touch()
        assert f'holding measure-quiet pid={os.getpid()}' not in status()
        assert not stale.exists()
        if kill_owner:
            killed.kill()
        else:
            os.kill(leader, 9)
        assert killed.wait(timeout=PATIENCE) == (-9 if kill_owner else 137)
        assert waiter.wait(timeout=PATIENCE) == 0
        eventually(lambda: stopped(leader) and stopped(child))
        eventually(lambda: not status())
    print('one-shot I/O, exit status, owner/leader/worker SIGKILL, and stale PID reaping: OK')

    # Kill the admitted monitor, not the wrapper or the timing command.
    orphaned = start('measure-quiet', 'echo "$$" > child\n' + WAIT
                     + 'echo orphan-ended >> order', 'end-orphan', hold_tests=True, stderr=sp.DEVNULL)
    command, = child_pids()
    with (root / 'queue' / 'quiet.lock').open() as unlocked_fd:
        # An unrelated open of the inode is not a nested lock holder.
        waiter = waiting('test', MARK, 'after-orphan', pass_fds=(unlocked_fd.fileno(),))
    kill_monitor(orphaned, command)
    assert not stopped(command)
    see('holding', 'measure-quiet', orphaned)
    after_kill = waiting('test', MARK, 'started-after-kill')
    assert waiter.poll() is None
    (root / 'end-orphan').touch()
    for proc in (waiter, after_kill):
        assert proc.wait(timeout=PATIENCE) == 0
    assert order()[-3] == 'orphan-ended', order()
    assert sorted(order()[-2:]) == ['after-orphan', 'started-after-kill'], order()
    eventually(lambda: not status())
    print('monitor SIGKILL keeps the orphaned timing command exclusive: OK')

    # Exercise the deadlines without waiting out the caps or exposing a test knob.
    short_gate = root / 'heavy-short.sh'
    script = HEAVY.read_text()
    caps = 'cap_seconds = 10 * 60 if hold_tests or not quiet else 2 * 60 * 60'
    assert script.count(caps) == 1
    assert script.count('${uptime%.*} + 60') == 1
    short_gate.write_text(script.replace(caps, 'cap_seconds = 3 if hold_tests else 1')
                          .replace('${uptime%.*} + 60', '${uptime%.*} + 4'))
    short_gate.chmod(0o700)
    # The nested command uses the normal script, but must die under the
    # enclosing shortened timer, without leaving a second holder behind.
    capped = start('measure', 'exec "$1" measure -- bash -ec "$2"', HEAVY, HANG, gate=short_gate, stderr=sp.PIPE)
    leader, child = child_pids()
    _, err = capped.communicate(timeout=PATIENCE)
    assert capped.returncode == 124 and b'10-minute' in err
    eventually(lambda: stopped(leader) and stopped(child))
    eventually(lambda: not status())
    for hold_tests in (False, True):
        capped = start('measure-quiet', HANG, gate=short_gate, hold_tests=hold_tests, stderr=sp.PIPE)
        leader, child = child_pids()
        _, err = capped.communicate(timeout=PATIENCE)
        assert capped.returncode == 124
        assert (b'10-minute' if hold_tests else b'2-hour') in err
        eventually(lambda: not status())
        eventually(lambda: stopped(leader) and stopped(child))
    print('session cap kills the workload and releases the quiet session: OK')

    # With the monitor dead, the timer must kill even uncooperative timing
    # work and release both locks without an external signal to the group.
    capped = start('measure-quiet', "trap '' TERM\n" + HANG, gate=short_gate, hold_tests=True, stderr=sp.DEVNULL)
    leader, child = child_pids()
    waiter = waiting('test', MARK, 'after-orphan-cap')
    kill_monitor(capped, leader)
    assert not stopped(leader)
    see('holding', 'measure-quiet', capped)
    assert waiter.poll() is None
    assert waiter.wait(timeout=PATIENCE) == 0
    eventually(lambda: stopped(leader) and stopped(child))
    eventually(lambda: not status())
    print('session cap survives monitor SIGKILL and releases both locks: OK')

    stuck = start('test', 'touch stuck-started\n' + WAIT, 'finish-stuck-test')
    eventually((root / 'stuck-started').exists)
    pending = waiting('measure-quiet', MARK, 'killed-hold-ran', hold_tests=True)
    pending.kill()
    assert pending.wait(timeout=PATIENCE) == -9
    eventually(lambda: not status())
    assert 'killed-hold-ran' not in order()
    assert start('test', 'true').wait(timeout=PATIENCE) == 0
    print('pending hold SIGKILL leaves no barrier: OK')

    draining = start('measure-quiet', MARK, 'must-not-run', gate=short_gate, hold_tests=True, stderr=sp.PIPE)
    assert start('test', MARK, 'test-during-timeout').wait(timeout=PATIENCE) == 0
    _, err = draining.communicate(timeout=PATIENCE)
    assert draining.returncode == 124 and b'could not drain' in err, err
    assert order()[-1] == 'test-during-timeout' and 'must-not-run' not in order(), order()
    assert stuck.poll() is None
    (root / 'finish-stuck-test').touch()
    assert stuck.wait(timeout=PATIENCE) == 0
    assert start('measure-quiet', 'true', hold_tests=True).wait(timeout=PATIENCE) == 0
    eventually(lambda: not status())
    print('admission deadline returns 124 without starting timing or retaining a lock: OK')


if __name__ == '__main__':
    with TemporaryDirectory(prefix='kova-heavy-check.', dir=os.environ.get('TMPDIR', '/var/tmp')) as root:
        with ExitStack() as children:
            check(Path(root), children)
