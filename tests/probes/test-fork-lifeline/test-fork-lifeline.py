"""A run's in-memory tests are forked from one helper, a server per worker: kova, helper, server and
test each die with the one that started them, and kova never waits for one that died. Each check starts `kova
test` in a session of its own, waits until its tests run, ends a process of the chain, and asserts that the run
ends at once and leaves no process of its session behind."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

kova, work = Path(sys.argv[1]).resolve(), Path(sys.argv[2])
pkg = work / 'sleepers'
(pkg / 'src').mkdir(parents=True)
(pkg / 'kova.toml').write_text('name = "sleepers"\nversion = "0.1.0"\n')
# Enough code that decoding its image takes a few MiB, which the helper must not keep (`heap_resident`).
STEPS = 600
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


def started(*args, **options):
    """`kova test` running its tests: kova, its helper, the servers and the tests they forked."""
    p = subprocess.Popen([kova, 'test', *args], cwd=pkg, env=env | options, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         start_new_session=True)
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


def heap(pid):
    """The heap of process `pid`, its anonymous mapping of 1 GiB: the KiB resident in it, and whether it can have
    huge pages, as it asked for them (`hg`) and the system allows them."""
    total, inside, found, asked = 0, False, False, False
    for line in Path(f'/proc/{pid}/smaps').read_text().splitlines():
        head = line.split()
        if not head[0].endswith(':'):
            low, high = (int(n, 16) for n in head[0].split('-'))
            inside = high - low >= 1 << 29 and len(head) == 5
        elif head[0] == 'Rss:' and inside:
            total += int(head[1])
            found = True
        elif head[0] == 'VmFlags:' and inside:
            asked |= 'hg' in head
    assert found, 'no heap found'
    allowed = Path('/sys/kernel/mm/transparent_hugepage/enabled')
    return total, asked and not (allowed.exists() and '[never]' in allowed.read_text())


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
p, helper, servers, tests = started(mimalloc_verbose='1')
assert len(servers) >= 1 and len(tests) >= 1, (servers, tests)
if sys.platform == 'linux':
    # A fork copies a page table entry for each small page: the helper has given back what loading freed. One whose
    # heap has huge pages keeps it.
    resident, huge = heap(helper)
    print(f'helper heap: {resident} KiB' + (', huge pages: not checked' if huge else ''))
    assert huge or resident <= 1024, resident
# kova killed: the helper, each server and each test die with the one that started it.
os.kill(p.pid, signal.SIGKILL)
ended(p, -signal.SIGKILL)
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
