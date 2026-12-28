"""A run's in-memory tests are forked from one helper, a server per worker: kova, helper, server and
test each die with the one that started them, and kova never waits for one that died. Each check starts `kova
test` in a session of its own, waits until its tests run, ends a process of the chain, and asserts that the run
ends at once and leaves no process of its session behind."""
import ctypes
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import time

kova, work = Path(sys.argv[1]).resolve(), Path(sys.argv[2])
pkg = work / 'sleepers'
(pkg / 'src').mkdir(parents=True)
(pkg / 'kova.toml').write_text('name = "sleepers"\nversion = "0.1.0"\n')
# Enough code that decoding its image takes about 8 MiB, which the helper must not keep in small pages.
STEPS = 2000
(pkg / 'src/sleepers.kova').write_text('pub fn minutes() u32 {\n    return step_0(5)\n}\n' + ''.join(f'''
fn step_{i}(n: u32) u32 {{
    if n > 1000 {{
        panic("too many: ${{n}}")
    }}
    return {f'step_{i + 1}(n)' if i + 1 < STEPS else 'n'}
}}
''' for i in range(STEPS)))
(pkg / 'src/sleepers.test.kova').write_text('import std\nimport std::time\nimport std::testing\n' + ''.join(f'''
test "sleeps {i}" (io: std::Io) {{
    if time::sleep(300s, io).error != null {{
        testing::expect(false)
    }}
    testing::expect(minutes() == 5)
}}
''' for i in range(4)))
# A test that kills its own server, first in the report's order, while the others sleep.
early = work / 'early'
(early / 'src').mkdir(parents=True)
(early / 'kova.toml').write_text('name = "early"\nversion = "0.1.0"\n')
(early / 'src/early.test.kova').write_text('''import std
import std::process
import std::time
import std::testing

test "a kills its server" (io: std::Io) {
    let killer = process::Command.new("sh", ["-c", "kill -9 $(ps -o ppid= -p $PPID)"])
    let out: process::Output = try killer.run(process::Stdin.Empty, io)
    testing::expect("${out.exit}" == "exit code 0")
    if time::sleep(300s, io).error != null {
        testing::expect(false)
    }
}
''' + ''.join(f'''
test "sleeps {i}" (io: std::Io) {{
    if time::sleep(300s, io).error != null {{
        testing::expect(false)
    }}
}}
''' for i in range(4)))
env = dict(os.environ, XDG_CACHE_HOME=str(work / 'cache'), TMPDIR=str(work))


def tree(session):
    """{pid: (parent, args)} of the processes of `session` still running: a process that died and that the
    subreaper that adopted it hasn't waited for yet (`<defunct>`) isn't."""
    if sys.platform == 'linux':
        out = subprocess.run(['ps', '-o', 'pid=,ppid=,stat=,args=', '--sid', str(session)], capture_output=True,
                             text=True).stdout
        rows = [line.split(None, 3) for line in out.splitlines() if line.strip()]
    else:
        # macOS's `ps` names no session: the session's processes are its leader's group, which none of them
        # leaves (the lifeline's guard, in a group of its own, isn't one of them).
        out = subprocess.run(['ps', '-A', '-o', 'pid=,ppid=,pgid=,stat=,args='], capture_output=True, text=True).stdout
        rows = [r[:2] + r[3:] for r in (line.split(None, 4) for line in out.splitlines() if line.strip())
                if int(r[2]) == session]
    return {int(r[0]): (int(r[1]), r[3] if len(r) > 3 else '') for r in rows if not r[2].startswith('Z')}


def guards(kova_pid):
    """macOS: the lifeline guard `kova_pid` started (`kova:parent-guard --internal-parent-guard PID FD`), if it
    still runs; it is in a group of its own, so `tree` doesn't see it. Linux has none."""
    if sys.platform == 'linux':
        return []
    out = subprocess.run(['ps', '-A', '-o', 'pid=,args='], capture_output=True, text=True).stdout
    return [line for line in out.splitlines() if f' --internal-parent-guard {kova_pid} ' in line]


def started(*args, setup=None, **options):
    """`kova test` running its tests: kova, its helper, the servers and the tests they forked. `setup` runs in
    kova's process before it."""
    p = subprocess.Popen([kova, 'test', *args], cwd=pkg, env=env | options, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         start_new_session=True, preexec_fn=setup)
    for _ in range(600):
        procs = tree(p.pid)
        helpers = [pid for pid, (parent, _) in procs.items() if parent == p.pid and 'exec-helper' in procs[pid][1]]
        servers = [pid for pid, (parent, _) in procs.items() if helpers and parent == helpers[0]]
        tests = [pid for pid, (parent, _) in procs.items() if parent in servers]
        if tests:
            return p, helpers[0], servers, tests
        time.sleep(0.1)
    p.kill()
    raise AssertionError(f'no forked test started: {procs}')


def small_pages(pid):
    """The KiB of its own memory process `pid` has resident in small pages: each is a page table entry a fork copies,
    where a huge page is one entry for 2 MiB. Read over the whole process, as how the heap's mapping looks (its size,
    flags and name) is the allocator's and the kernel's choice."""
    lines = (line.split() for line in Path(f'/proc/{pid}/smaps_rollup').read_text().splitlines()[1:])
    kib = {fields[0]: int(fields[1]) for fields in lines}
    return kib['Anonymous:'] - kib['AnonHugePages:']


def no_huge_pages():
    """Refuse this process and those it starts huge pages."""
    if sys.platform == 'linux':
        pr_set_thp_disable = 41
        assert ctypes.CDLL(None).prctl(pr_set_thp_disable, *map(ctypes.c_ulong, (1, 0, 0, 0))) == 0


def helper_heap():
    """How often the heap of a run's helper asked for huge pages, and gave memory back. Each request is made to take
    20 ms, so what loading frees is free for longer than the 10 ms after which mimalloc gives it back by default.
    glibc's own heap, the range that `brk` moves the end of, isn't counted: on arm64 glibc asks for huge pages there
    when it grows by 2 MiB, which the random start of that range decides."""
    # A test that ends, in the package for this run alone: the others' tests all sleep.
    ends = pkg / 'src/ends.test.kova'
    ends.write_text('import std::testing\n\ntest "ends" {\n    testing::expect(minutes() == 5)\n}\n')
    out = subprocess.run(['strace', '-ff', '-o', work / 'trace', '-e', 'trace=execve,madvise,brk',
                          '-e', 'inject=madvise:delay_exit=20000', kova, 'test', '--name=ends'],
                         cwd=pkg, env=env, capture_output=True, text=True)
    ends.unlink()
    assert out.returncode == 0 and '1 passed' in out.stdout + out.stderr, (out.stdout, out.stderr)
    traces = [path.read_text() for path in work.glob('trace.*')]
    helpers = [trace for trace in traces if '--internal-native-helper' in trace]
    assert len(helpers) == 1, traces
    ends_of_brk = [int(end, 16) for end in re.findall(r'^brk\(.*= (0x[0-9a-f]+)', helpers[0], re.MULTILINE)]
    asked = [int(at, 16) for at in re.findall(r'^madvise\((0x[0-9a-f]+), .*MADV_HUGEPAGE', helpers[0], re.MULTILINE)]
    return (sum(not min(ends_of_brk) <= at < max(ends_of_brk) for at in asked), helpers[0].count('MADV_DONTNEED'))


def ended(p, status, within=10):
    out, err = p.communicate(timeout=within)
    for _ in range(50):
        left = tree(p.pid) or guards(p.pid)
        if not left:
            break
        time.sleep(0.1)
    assert not left, left
    assert p.returncode == status, (p.returncode, out, err)
    return out, err


# Each test forks from its worker's server even with allocator options that reserve nothing.
# Refused huge pages, the helper has given back what loading freed: about 2.5 MiB is left in small pages, and 10 MiB when
# it keeps it.
p, helper, servers, tests = started(setup=no_huge_pages, mimalloc_verbose='1')
assert len(servers) >= 1 and len(tests) >= 1, (servers, tests)
small = small_pages(helper) if sys.platform == 'linux' else 0
# kova killed: the helper, each server and each test die with the one that started it.
os.kill(p.pid, signal.SIGKILL)
ended(p, -signal.SIGKILL)
assert small <= 5 << 10, f'the helper keeps {small} KiB in small pages'
# A helper that asks for huge pages keeps them whole: it gives nothing back, and one that doesn't ask does. Its memory
# can't tell: Linux may refuse one of the pages it asked for, which leaves as much in small pages as splitting one.
if sys.platform == 'linux':
    asked, gave_back = helper_heap()
    print(f'the helper asked for huge pages {asked} times and gave memory back {gave_back} times')
    assert (asked > 0) != (gave_back > 0), 'the helper splits its huge pages, or keeps small ones'
# SIGTERM to kova alone: it ends the helper, and the rest with it, then itself by the signal.
p, *_ = started()
os.kill(p.pid, signal.SIGTERM)
ended(p, -signal.SIGTERM)
# Ctrl-C, to the whole group.
p, *_ = started()
os.killpg(p.pid, signal.SIGINT)
ended(p, -signal.SIGINT)
# Each server stopped, then kova killed: a stopped process dies of SIGKILL, its parent's death's too.
p, helper, servers, tests = started()
for pid in servers:
    os.kill(pid, signal.SIGSTOP)
os.kill(p.pid, signal.SIGKILL)
ended(p, -signal.SIGKILL)
# The helper stopped, then killed: its servers and tests die with it, and the run fails at once.
p, helper, servers, tests = started('--name=sleeps 0')
os.kill(helper, signal.SIGSTOP)
os.kill(helper, signal.SIGKILL)
out, err = ended(p, 1)
assert b'error: NativeHelperSetup' in out + err, (out, err)
# An early error while other servers' tests run: the run ends at once, and they with it.
p = subprocess.Popen([kova, 'test'], cwd=early, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                     start_new_session=True)
out, err = ended(p, 1, within=30)
assert b'error: NativeHelperSetup' in out + err, (out, err)
# A server that dies fails its test with a setup error, and the run doesn't wait for anything.
p, helper, servers, tests = started('--name=sleeps 0')
os.kill(servers[0], signal.SIGKILL)
out, err = ended(p, 1)
assert b'error: NativeHelperSetup' in out + err, (out, err)
# The helper killed: likewise.
p, helper, servers, tests = started('--name=sleeps 0')
os.kill(helper, signal.SIGKILL)
out, err = ended(p, 1)
assert b'error: NativeHelperSetup' in out + err, (out, err)
# A test killed is a test that failed, as one a helper of its own ran.
p, helper, servers, tests = started('--name=sleeps 0')
os.kill(tests[0], signal.SIGKILL)
out, _ = ended(p, 1)
assert b'killed by signal 9' in out, out
print('test fork lifeline: kova, helper, server and test die with the one that started them; '
      'TERM, INT, a dead server or helper end the run at once, with no process left')

# One worker, so these adjacent tests can share a fork. Compare the entire
# report (including order, traces and replay commands) with forced singles.
if sys.platform == 'linux' and os.uname().machine == 'x86_64':
    def one_cpu():
        os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})

    shared = pkg / 'quiet.test.kova'
    shared.write_text('''import std::testing

fn recurse(n: u32) u32 {
    if n == 0 {
        return 0
    }
    return 1 + recurse(n - 1)
}

test "a hash is the same every run" {
    testing::expect(u64(1).hash() == 18000273543427585355)
}

test "another name hashes with another seed" {
    testing::expect(u64(1).hash() == 8079384728038035956)
}

test "fails in the middle" {
    testing::expect(false)
}

test "after failure" {}

test "panics in the middle" {
    panic("unexpected panic")
}

test "after panic" {}

test "overflows" {
    testing::expect(recurse(10_000_000) == 10_000_000)
}

test "after overflow" {}

test "expects a panic" panics "expected" {
    panic("expected")
}
''')
    env.pop('KOVA_TEST_FRESH', None)

    def report(**options):
        result = subprocess.run([kova, 'test', shared.name], cwd=pkg, env=env | options,
                                preexec_fn=one_cpu, capture_output=True, timeout=30)
        assert result.returncode == 1, result
        # Stack randomization changes the number of frames before the guard.
        return re.sub(rb'\xc3\x97 [0-9]+', b'REPEATS', result.stdout), result.stderr

    alone = report(KOVA_TEST_FRESH='1')
    together = report()
    assert together == alone, (alone, together)
    assert b'9 tests: 6 passed, 3 failed' in together[0] and b'stack overflow' in together[0], together
    assert report()[0].count(b'cached  ') == 6

    # The second test never acknowledges a pass. Cancel while the worker
    # waits on its socket, then kill just the child and check that the server
    # retries the interrupted test alone (another child that hangs).
    shared.write_text('''test "before the loop" {}

test "loops" {
    for {}
}

test "after the loop" {}
''')
    p, *_ = started(shared.name, setup=one_cpu)
    p.send_signal(signal.SIGINT)
    ended(p, -signal.SIGINT)
    p, _, servers, tests = started(shared.name, setup=one_cpu)
    try:
        os.kill(tests[0], signal.SIGKILL)
        for _ in range(100):
            if any(parent in servers and pid not in tests for pid, (parent, _) in tree(p.pid).items()):
                break
            time.sleep(0.05)
        else:
            raise AssertionError('the interrupted test was not retried')
    finally:
        p.terminate()
        ended(p, -signal.SIGTERM)

    # On a pair of sibling CPUs even an idle machine has only one physical
    # core available. A slow test can outlast the single-server trial. Its
    # server must reap it, not leave it to an enclosing process to collect.
    cpus = os.sched_getaffinity(0)
    siblings = {}
    for cpu in cpus:
        topology = Path(f'/sys/devices/system/cpu/cpu{cpu}/topology/thread_siblings_list')
        if topology.is_file():
            siblings.setdefault(topology.read_text(), set()).add(cpu)
    pair = next((group for group in siblings.values() if len(group) == 2), None)
    if pair and ctypes.CDLL(None).prctl(36, 1, 0, 0, 0) == 0:  # PR_SET_CHILD_SUBREAPER
        # Enough pass-key work for a measurable interval even in a release build.
        source = (pkg / 'src/sleepers.kova').read_text()
        shared.write_text('''import std::testing

test "before slow" {
''' + ''.join(f'    testing::expect(minutes_{i}() == 5)\n' for i in range(8)) + '''}

test "slow" {
    var n: u32 = 0
    for n < 2_000_000_000 {
        n += 1
    }
    testing::expect(n == 2_000_000_000)
}

test "after slow" {}
''' + ''.join(source.replace('minutes', f'minutes_{i}').replace('step_', f'step_{i}_') for i in range(8)))
        for label in (b'pass', b'cached'):
            result = subprocess.run([kova, 'test', shared.name], cwd=pkg, env=env, capture_output=True,
                                    preexec_fn=lambda: os.sched_setaffinity(0, pair), timeout=30)
            reports = re.findall(rb'^(pass|cached)  quiet\.test\.kova "(.*)"$', result.stdout, re.M)
            assert result.returncode == 0 and reports == [
                (label, name) for name in (b'before slow', b'slow', b'after slow')], result
            try:
                leftover = os.waitpid(-1, os.WNOHANG)
            except ChildProcessError:
                continue
            raise AssertionError(f'the test runner left a child behind: {leftover}')

        assert ctypes.CDLL(None).prctl(36, 0, 0, 0, 0) == 0
        # A trial server that dies is still a setup failure. Force new pass
        # keys; not every host can sample load or start a trial.
        shared.write_text(shared.read_text().replace('slow', 'slow again'))
        killed = subprocess.run(['strace', '-f', '-e', 'trace=pidfd_open', '-e', 'inject=pidfd_open:signal=SIGKILL',
                                 kova, 'test', shared.name], cwd=pkg, env=env, capture_output=True,
                                preexec_fn=lambda: os.sched_setaffinity(0, pair), timeout=30)
        if b'pidfd_open(' in killed.stderr:
            assert killed.returncode == 1 and b'NativeHelperSetup' in killed.stdout + killed.stderr, killed
        else:
            assert killed.returncode == 0, killed
