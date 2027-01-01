"""A cached verdict belongs to the selected, built test and its inputs."""
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import resource
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
from kova_output import has_test_rows, test_counts, test_report  # noqa: E402

kova, work = map(Path, sys.argv[1:])
LINUX = sys.platform.startswith('linux')
env = dict(os.environ, XDG_CACHE_HOME=str(work / 'cache'), KOVA_CACHE_MIB='64')
env.pop('KOVA_TEST_FRESH', None)


def put(path, text):
    path = work / path
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    return path


def run(*flags, cwd='app', status=0, stack=None, exe=kova, **env_override):
    def limit_stack():
        _, hard = resource.getrlimit(resource.RLIMIT_STACK)
        resource.setrlimit(resource.RLIMIT_STACK, (stack, hard))

    result = subprocess.run([exe, 'test', *flags], cwd=work / cwd, capture_output=True,
                            env=dict(env, **env_override), text=True, timeout=30,
                            preexec_fn=limit_stack if stack is not None else None)
    assert result.returncode == status, (flags, result)
    return result.stdout


def verdicts(output, **tests):
    report = test_report(output)
    assert report is not None, output
    rows = {row.name: row.status for row in report[1]}
    assert rows == tests, output


put('app/kova.toml', 'name = "app"\nversion = "0.1.0"\n')
answer = put('app/src/number/number.kova', 'pub fn answer() u32 {\n    return 42\n}\n')
put('app/src/number/number.test.kova', 'test "sibling" {}\n')
put('app/cmd/show/main.kova', 'fn main() {}\n')
put('app/cmd/show/main.test.kova', 'test "command" {}\n')
put('app/src/app.test.kova', '''import app::number
import std
import std::fs
import std::testing
import std::time

fn show() {
    debug_print("not cached")
}

fn invoke(action: fn()) {
    action()
}

test "plain" {
    testing::expect(number::answer() == 42)
}

fn cutoff_ends_receive(rx: std::Receiver<u64>, cpu: std::Cpu) bool {
    return rx.receive(cpu) == null && cpu.cancelled()
}

test "world" (sim: testing::World) {
    let io: std::Io = sim.io()
    // A CPU task's channel wait is bounded by the simulated clock, not the host's.
    let cpu = io.cpu()
    let stop = std::Stop.new()
    let cpu_cutoff = cpu.until(stop.after(2s))
    let ch = std::Channel<u64>.new(0)
    let start = time::monotonic(io)
    stop.request()
    testing::expect(!cpu_cutoff.cancelled())
    let cancelled: bool
    taskgroup (cpu_cutoff) {
        cancelled = spawn cutoff_ends_receive(ch.receiver, cpu_cutoff)
    }
    testing::expect(cancelled)
    testing::expect(time::monotonic(io) - start == 2s)
    if try fs::stat("/work/testdata/input", io) != null {
        var f = try fs::FileReader.open("/work/testdata/input", io)
        testing::expect(try f->read_all(16, io) == "good")
    }
}

test "real" (io: std::Io) {
    testing::expect(try fs::stat("app.test.kova", io) != null)
}

test "debug" {
    invoke(show)
}

test "stop request state" {
    let stop = std::Stop.new()
    let delayed: std::Stop = stop.after(1h)
    stop.request()
    testing::expect(!delayed.requested())
}

// A test's hash seed comes from its name, so neither a hash nor a map keeps its pass from reuse.
test "salted" {
    testing::expect(u64(1).hash() != u64(2).hash())
}

test "map" {
    var m = Map<String, u32>.new()
    m->put("a", 1)
    m->put("b", 2)
    testing::expect(m.get("b") == 2)
}

test "panic" panics "expected" {
    panic("expected message")
}
''')
cold = dict.fromkeys(('plain', 'world', 'real', 'debug', 'stop request state', 'salted', 'map', 'panic', 'sibling', 'command'), 'pass')
warm = cold | dict.fromkeys(('plain', 'world', 'stop request state', 'salted', 'map', 'panic', 'sibling', 'command'), 'cached')
verdicts(run('--no-cache'), **cold)
verdicts(run(KOVA_TEST_FRESH='1'), **cold)
verdicts(run(), **cold)  # Neither override writes a receipt.
out = run()
verdicts(out, **warm)
assert test_counts(out, 10, cached=8) and ': not cached\n' in out, out
# A report of what the compiler checked changes nothing it sends a test, so the passes stay.
(work / 'census').mkdir()
verdicts(run(KOVA_INTERNAL_FACTS_CENSUS=str(work / 'census')), **warm)
reports = [json.loads(path.read_text()) for path in (work / 'census').glob('*.json')]
assert any(row['counts']['checked']['rows'] > 0 for row in reports), reports
assert any(row['profile']['obligation_transitions'] > 0 for row in reports), reports
for row in reports:
    for counts in row['counts'].values():
        assert counts['expected'] == counts['exported'] == counts['validated'], row
    # Structural validation alone cannot certify ownership obligations.
    profile = row['profile']
    assert profile['obligation_bodies'] == row['counts']['checked']['validated'], row
    assert profile['obligation_edges'] >= profile['obligation_bodies'], row
    assert profile['obligation_transitions'] >= 0, row
verdicts(run(KOVA_INTERNAL_WALK_GROWTH_OOM='off'), **cold)  # One the runtime reads.
verdicts(run(LD_BIND_NOW='1'), **cold)
verdicts(run('--seed=17'), **cold)
verdicts(run('--internal-checked-heap'), **cold)

# Listing cannot write passes, and matching a cached name never runs an unselected test.
select = ('src/number/number.test.kova', '--name=sibling')
listed = dict(XDG_CACHE_HOME=str(work / 'listed'))
assert run('--list', *select, **listed) == 'src/number/number.test.kova: sibling\n'
verdicts(run(*select, **listed), sibling='pass')
# A narrowed selection sends a test what the whole package sends it, so it reuses its pass.
verdicts(run(*select), sibling='cached')
assert not run(select[0], '--name=plain', status=1)
verdicts(run('cmd/show'), command='cached')
verdicts(run('cmd/show/main.test.kova', '--name=command'), command='cached')

# A missing tree was cacheable. An empty directory, changed bytes and a dangling link are not.
fixtures = work / 'app/src/testdata'
fixtures.mkdir()
verdicts(run(), **(warm | {'world': 'pass'}))
fixture = put('app/src/testdata/input', 'good')
verdicts(run(), **(warm | {'world': 'pass'}))
fixture.write_text('bad')
verdicts(run(status=1), **(warm | {'world': 'FAIL'}))
verdicts(run(status=1), **(warm | {'world': 'FAIL'}))
fixture.unlink()
fixtures.rmdir()
fixtures.symlink_to('missing-target')
verdicts(run(), **(warm | {'world': 'pass'}))
fixtures.unlink()
verdicts(run(), **warm)

# A pass is keyed by what its test is sent: an edit reruns the tests that reach it, and no other.
answer.write_text(answer.read_text().replace('42', '6 * 7'))
verdicts(run(), **(warm | {'plain': 'pass'}))
verdicts(run(), **warm)
# A test sorted first introduces new cleanup and recursive walk recipes.
# Neither the existing map nor a walk of a different type changes.
walk = '''import std
import std::testing

enum Tree implements std::Equality, std::Hash {
    Leaf,
    Node {
        left: indirect Tree,
        right: indirect Tree,
    },
}

test "walk" {
    let x = Tree.Node{ left: Tree.Leaf, right: Tree.Leaf }
    let y = x.clone()
    testing::expect(x == y && x.hash() == y.hash())
    testing::expect("${x}" == "Tree.Node{ left: Tree.Leaf, right: Tree.Leaf }")
}
'''
original = put('app/src/walk.test.kova', walk)
verdicts(run(), **(warm | {'walk': 'pass'}))
added = put('app/src/added.test.kova', walk.replace('Tree', 'Other').replace('"walk"', '"added"').replace(
    '    let x', '''    var m = Map<u32, List<u16>>.new()
    m->put(1, List<u16>.new())
    let x'''))
verdicts(run(), **(warm | {'walk': 'cached', 'added': 'pass'}))
verdicts(run(), **(warm | {'walk': 'cached', 'added': 'cached'}))
added.unlink()
original.unlink()
verdicts(run(), **warm)
# A copy of the package elsewhere is sent the same bytes.
shutil.copytree(work / 'app', work / 'copy')
verdicts(run(cwd='copy'), **warm)
shutil.rmtree(work / 'copy')
answer.write_text(answer.read_text().replace('6 * 7', '43'))
for _ in range(2):
    verdicts(run(status=1), **(warm | {'plain': 'FAIL'}))

# A test that reaches `std`'s C always runs, but for the libraries whose bytes are in its key, as maths is.
put('stdc/kova.toml', 'name = "stdc"\nversion = "0.1.0"\n')
put('stdc/src/stdc.test.kova', '''import std::crypto
import std::math
import std::testing

test "digest" {
    testing::expect(crypto::sha512("abc")[0] == 0xdd)
}

test "sine" {
    testing::expect(math::sin(0.0) == 0.0)
}

test "beside" {}
''')
verdicts(run(cwd='stdc'), digest='pass', sine='pass', beside='pass')
verdicts(run(cwd='stdc'), digest='pass', sine='cached', beside='cached')

# Local dependencies are read in place; their emitted code must invalidate a pass.
put('consumer/kova.toml', 'name = "consumer"\nversion = "0.1.0"\n\n[deps]\nsupplier = { path = "../supplier" }\n')
put('supplier/kova.toml', 'name = "supplier"\nversion = "0.1.0"\n')
supplier = put('supplier/src/answer.kova', 'pub fn answer() u32 {\n    return 42\n}\n')
put('consumer/src/bridge/bridge.kova', '''import supplier

pub fn answer() u32 {
    return supplier::answer()
}
''')
put('consumer/src/helper.test.kova', '''import consumer::bridge

fn answer() u32 {
    return bridge::answer()
}
''')
put('consumer/src/use.test.kova', '''import std::testing

test "local dependency" {
    testing::expect(answer() == 42)
}
''')
select = ('src/use.test.kova',)
# The pass's key is of what the test reaches, so it holds with KOVA_CACHE=0 too:
# unlike --no-cache, that keeps the pass cache.
verdicts(run(*select, cwd='consumer', KOVA_CACHE='1'), **{'local dependency': 'pass'})
verdicts(run(*select, cwd='consumer', KOVA_CACHE='0'), **{'local dependency': 'cached'})
# A layout-only change beyond the selected test's helper must fail before any cache lookup.
misnamed = supplier.rename(supplier.with_name('Answer.kova'))
out = run(*select, cwd='consumer', status=1)
assert '../supplier/src/Answer.kova:1:1: error[file-name]' in out, out
assert not has_test_rows(out), out
misnamed.rename(supplier)
verdicts(run(*select, cwd='consumer', KOVA_CACHE='1'), **{'local dependency': 'cached'})
# Reusing the caller's digest must not hide a change through the bridge.
supplier.write_text(supplier.read_text().replace('42', '43'))
verdicts(run(*select, cwd='consumer', KOVA_CACHE='1', status=1), **{'local dependency': 'FAIL'})

# A real C call can observe or change the host, even without an Io parameter.
put('foreign/kova.toml', 'name = "foreign"\nversion = "0.1.0"\n\n[c]\nsources = ["answer.c"]\n')
put('foreign/c.h', 'int answer(void);\n')
foreign = put('foreign/answer.c', 'int answer(void) { return 42; }\n')
put('foreign/src/foreign.test.kova', '''import c

#c(never_blocks)
test "calls C" {
    if c::answer() != 42 {
        panic("C must run")
    }
}
''')
for _ in range(2):
    verdicts(run(cwd='foreign'), **{'calls C': 'pass'})
foreign.write_text(foreign.read_text().replace('42', '43'))
verdicts(run(cwd='foreign', status=1), **{'calls C': 'FAIL'})

# An expected-panic receipt includes the required message, not just the test entry code.
put('note.test.kova', 'test "criterion" panics "right" {\n    panic("right message")\n}\n')
verdicts(run('note.test.kova', cwd='.'), criterion='pass')
verdicts(run('note.test.kova', cwd='.'), criterion='cached')
put('note.test.kova', 'test "criterion" panics "wrong" {\n    panic("right message")\n}\n')
for _ in range(2):
    verdicts(run('note.test.kova', cwd='.', status=1), criterion='FAIL')

# A raw pointer's object representation can expose ASLR without C or Io.
put('address.test.kova', '''import std::ptr
import std::testing

fn first_byte() u8 {
    let x: u64 = 42
    let p = ptr::of(x)
    let bytes: Ptr<u8> = ptr::cast(ptr::of(p))
    return ptr::read_bytes(bytes, 8)[0]
}

test "address bytes" {
    let byte: u8 = first_byte()
    testing::expect(u16(byte) < 256)
}
''')
for _ in range(2):
    verdicts(run('address.test.kova', cwd='.'), **{'address bytes': 'pass'})

# Explicit resource limits aren't test arguments, but can change a verdict.
_, hard_stack = resource.getrlimit(resource.RLIMIT_STACK)
# 70 000 frames of `recurse`, 80 bytes each on x86-64 and 48 on arm64, overflow 2 MiB, not 8 MiB.
low, high = 2 << 20, 8 << 20
if hard_stack == resource.RLIM_INFINITY or hard_stack >= high:
    recursion = '''fn recurse(n: u32) u32 {
    if n == 0 {
        return 0
    }
    return 1 + recurse(n - 1)
}

test "finite recursion"CRITERION {
    if recurse(70_000) != 70_000 {
        panic("wrong result")
    }
}
'''
    put('overflow.test.kova', recursion.replace('CRITERION', ' panics "stack overflow"'))
    put('finite.test.kova', recursion.replace('CRITERION', ''))
    finite = 'finite recursion'
    verdicts(run('finite.test.kova', cwd='.', stack=high), **{finite: 'pass'})
    verdicts(run('finite.test.kova', cwd='.', stack=high), **{finite: 'cached'})
    verdicts(run('finite.test.kova', cwd='.', stack=low, status=1), **{finite: 'FAIL'})
    for _ in range(2):
        verdicts(run('overflow.test.kova', cwd='.', stack=low), **{finite: 'pass'})
    verdicts(run('overflow.test.kova', cwd='.', stack=high, status=1), **{finite: 'FAIL'})

# Release, sanitizers and a zero cache budget do not take a warm dev pass.
solo = ('cmd/show/main.test.kova',)
verdicts(run(*solo), command='cached')
verdicts(run(*solo, '--release'), command='pass')
verdicts(run(*solo, '--internal-test-timeout=10'), command='pass')
if shutil.which('clang') and LINUX:  # Sanitized code is made on Linux alone.
    verdicts(run(*solo, '--sanitize', CC='clang'), command='pass')
verdicts(run(*solo, KOVA_CACHE_MIB='0'), command='pass')

# A damaged pass set holds no pass, then race publishers in the same cache. The package's passes are
# one store entry: a 41-byte envelope, then 36 bytes a pass (its 32-byte key, when it was last used).
isolated = dict(XDG_CACHE_HOME=str(work / 'isolated'))
verdicts(run(*solo, **isolated), command='pass')
store = work / 'isolated/kova/store-v1'


def pass_set(path):
    data = path.read_bytes()
    return len(data) == 41 + 36 and abs(int.from_bytes(data[-4:], 'little') - time.time()) < 3600


[blob] = [p for p in store.glob('??/*') if not p.name.startswith('.') and pass_set(p)]
data = blob.read_bytes()
blob.write_bytes(data[:41] + bytes([data[41] ^ 1]) + data[42:])  # a byte of its key
verdicts(run(*solo, **isolated), command='pass')
blob.write_bytes(data[:-1])
verdicts(run(*solo, **isolated), command='pass')
blob.unlink()
with ThreadPoolExecutor(2) as workers:
    for output in workers.map(lambda _: run(*solo, **isolated), range(2)):
        assert test_report(output)[1][0].status in ('pass', 'cached'), output
verdicts(run(*solo, **isolated), command='cached')

# Two checkouts of one package with different tests, each run writing new passes at the same time as
# the other: a rerun of each finds all of its own.
together = dict(XDG_CACHE_HOME=str(work / 'together'))
sides = ('left', 'right')
for side in sides:
    put(f'{side}/kova.toml', 'name = "shared"\nversion = "0.1.0"\n')
for n in range(3):
    for side in sides:
        put(f'{side}/src/{side}.test.kova', ''.join(f'test "{side} {n} {i}" {{}}\n' for i in range(8)))
    names = {side: [f'{side} {n} {i}' for i in range(8)] for side in sides}
    with ThreadPoolExecutor(2) as workers:
        for side, output in zip(sides, workers.map(lambda side: run(cwd=side, **together), sides)):
            verdicts(output, **dict.fromkeys(names[side], 'pass'))
    for side in sides:
        verdicts(run(cwd=side, **together), **dict.fromkeys(names[side], 'cached'))

# Change an installation without touching the compiler binary or emitted test image.
# macOS saves a pass only if no directory up to the one that holds `bin` changed, so that isn't `work`.
install = work / 'install/bin/kova'
rel_runtime = Path('kova-runtime/libkova-runtime-dev.so' if LINUX else 'kova-runtime/libkova-runtime-dev-threads.dylib')
runtime = install.parent / rel_runtime
runtime.parent.mkdir(parents=True)
subprocess.run(['cp', '--reflink=auto' if LINUX else '-c', kova, install], check=True)
# An install's sealed snapshot selects its own runtime, and `kova` refuses to start beside any other, as this
# one: neither the whole install nor its bytes. So read the sources live here, from the install under test.
live = {}
bin_dir = kova.parent
if 'KOVA_SELFHOST_STD_SOURCE' not in env:
    bin_dir = Path(env.get('KOVA_SELFHOST_RUNTIME_BIN', bin_dir))
    assets = bin_dir / 'kova-runtime'
    live['KOVA_SELFHOST_STD_SOURCE'] = str(assets / 'snapshot/lib/std')
    # Passes are kept only for a known runtime build, which live sources don't name.
    live['KOVA_SELFHOST_RUNTIME_ID'] = (assets / 'std.inputs').read_bytes()[:32].hex()
shutil.copyfile(bin_dir / rel_runtime, runtime)
if LINUX:
    # A real-I/O test shares the helper with a cacheable one. Neither it nor a
    # child it starts should inherit the descriptors used to load the image.
    put('pins/pins.test.kova', '''import std
import std::math
import std::process
import std::testing

test "pinned" {
    testing::expect(math::sin(0.0) == 0.0)
}

test "descriptors" (io: std::Io) {
    let cmd = process::Command.new("sh", ["check"])
    let result = try cmd.run(process::Stdin.Empty, io)
    testing::expect(result.exit == process::Exit.Exited{ code: 0 })
}
''')
    put('pins/check', '''for fd in /proc/$$/fd/* /proc/$PPID/fd/*; do
    case $(readlink "$fd") in */kova-runtime/*.so) exit 1;; esac
done
exit 0
''')
    pins = dict(cwd='pins', exe=install, **live)
    if os.uname().machine == 'x86_64':
        env.pop('TEST_POPCNT', None)
        # Model a CPU that changes after exec. The compiler always sees false. The helper
        # sees either answer, with the same runtime bytes and a query through a function value.
        shim = put('cpu.c', '''#include <stdlib.h>
#include <string.h>
extern char *program_invocation_name;
_Bool kova_native_has_popcnt(void) {
    return strcmp(program_invocation_name, "kova:exec-helper") == 0 && getenv("TEST_POPCNT") != NULL;
}
''')
        put('pins/cpu.test.kova', '''import std::cpu::x86_64
import std::testing

test "query" {
    let ask: fn() bool = x86_64::has_popcnt
    testing::expect(!ask())
}

test "unrelated" {}
''')
        subprocess.run(['cc', '-shared', '-fPIC', shim, '-Wl,--no-as-needed', bin_dir / rel_runtime, '-o', runtime], check=True)
        verdicts(run('cpu.test.kova', **pins), query='pass', unrelated='pass')
        verdicts(run('cpu.test.kova', **pins), query='cached', unrelated='cached')
        verdicts(run('cpu.test.kova', status=1, TEST_POPCNT='1', **pins), query='FAIL', unrelated='cached')
        shutil.copyfile(bin_dir / rel_runtime, runtime)
    for flags in ((), ('--no-cache',)):
        missing = run('pins.test.kova', '--name=pinned', *flags, status=1, **pins)
        assert 'kova-runtime/std/math.so' in missing and 'reinstall Kova' in missing, missing
    math = runtime.parent / 'std/math.so'
    math.parent.mkdir()
    shutil.copyfile(bin_dir / 'kova-runtime/std/math.so', math)
    verdicts(run('pins.test.kova', **pins), pinned='pass', descriptors='pass')
    verdicts(run('pins.test.kova', **pins), pinned='cached', descriptors='pass')

put('runtime/sequence.test.kova', '''import std
import std::fs
import std::time

test "wait for parent" (io: std::Io) {
    try fs::FileWriter.open("started", fs::IfExists.Truncate, io)
    for try fs::stat("continue", io) == null {
        try time::sleep(10ms, io)
    }
}

test "plain" {}
''')
resume = put('runtime/continue', '')
sequence = dict(cwd='runtime', exe=install, **live)
verdicts(run('sequence.test.kova', **sequence), **{'wait for parent': 'pass', 'plain': 'pass'})
verdicts(run('sequence.test.kova', **sequence), **{'wait for parent': 'pass', 'plain': 'cached'})
with runtime.open('ab') as dso:
    dso.write(b'\x00')  # A different installed file, still loadable.
verdicts(run('sequence.test.kova', **sequence), **{'wait for parent': 'pass', 'plain': 'pass'})

# A run decides which passes it reuses before any test starts, while the runtime is the one they
# were taken with; the first child has mapped it. Removed meanwhile, it ends no test of that run,
# and the next run, which can't find it, reuses no pass and fails.
resume.unlink()
started = work / 'runtime/started'
started.unlink()
with subprocess.Popen([install, 'test', 'sequence.test.kova'], cwd=started.parent,
                      env=env | live, text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
    try:
        deadline = time.monotonic() + 15
        while not started.exists() and child.poll() is None and time.monotonic() < deadline:
            time.sleep(0.01)
        assert started.exists(), 'test never entered the runtime'
        runtime.unlink()
        resume.touch()
        out, err = child.communicate(timeout=15)
        assert child.returncode == 0, (out, err)
        verdicts(out, **{'wait for parent': 'pass', 'plain': 'cached'})
    finally:
        if child.poll() is None:
            child.kill()
gone = subprocess.run([install, 'test', 'sequence.test.kova'], cwd=started.parent, env=env | live, text=True,
                      capture_output=True, timeout=30)
assert gone.returncode != 0 and 'reinstall Kova' in gone.stdout + gone.stderr, gone
assert not has_test_rows(gone.stdout, 'cached'), gone


# A host-dependent call keeps every test that can reach it running, even where it prints nothing:
# through a chain of calls, a function value, an interface's table or a spawned task. A test
# beside them that can't reach it reuses its pass, and renaming that test runs it again.
put('reach/kova.toml', 'name = "reach"\nversion = "0.1.0"\n')
reach = put('reach/src/reach.test.kova', '''import std
import std::testing

fn report(n: u32) u32 {
    if n == 12345 {
        debug_print("never")
    }
    return n
}

fn middle(n: u32) u32 {
    return report(n)
}

fn outer(n: u32) u32 {
    return middle(n)
}

test "chain" {
    testing::expect(outer(3) == 3)
}

fn apply(f: fn(u32) u32, n: u32) u32 {
    return f(n)
}

fn same(n: u32) u32 {
    return n
}

test "function value" {
    testing::expect(apply(report, 4) == 4)
}

interface Step {
    fn (s: Self).run(n: u32) u32
}

struct Quiet implements Step {
    k: u32,
}

fn (q: Quiet).run(n: u32) u32 {
    return report(n) + q.k
}

fn step(s: Step, n: u32) u32 {
    return s.run(n)
}

test "interface" {
    testing::expect(step(Quiet{ k: 1 }, 5) == 6)
}

test "task" (sim: testing::World) {
    let io: std::Io = sim.io()
    let total: u32
    taskgroup (io) {
        total = spawn report(6)
    }
    testing::expect(total == 6)
}

test "beside" {
    testing::expect(apply(same, 7) == 7)
}
''')
reached = dict.fromkeys(('chain', 'function value', 'interface', 'task'), 'pass')
verdicts(run(cwd='reach'), **reached, beside='pass')
verdicts(run(cwd='reach'), **reached, beside='cached')
reach.write_text(reach.read_text().replace('test "beside"', 'test "renamed"'))
verdicts(run(cwd='reach'), **reached, renamed='pass')
verdicts(run(cwd='reach'), **reached, renamed='cached')

print('test passes: cache hits, live inputs, selection, edits by reach, std C, host effects by reach, renames, overrides, corruption, concurrent publication and concurrent sets')

# Code added in another file, which sorts first, leaves the passes of the tests that don't reach it:
# a function with an anonymous function, a test with one (counted before the one the task test spawns
# in, where a function's isn't), a type, an instance of a generic type and an
# implementation of an interface. Each would shift a running number that names what the other
# tests reach (their closures, their types' equality, hash, clone and display, their interface
# tables, `std::Io`'s included, a task spawned in an anonymous function), so the names come from
# what they are for instead.
put('names/kova.toml', 'name = "names"\nversion = "0.1.0"\n')
put('names/src/lib.kova', '''import std

struct Point implements std::Equality, std::Hash {
    x: u64,
    y: u64,
}

struct Named {
    name: String,
    tags: List<String>,
}

interface Shape {
    fn (s: Self).area() u64
}

struct Square implements Shape {
    side: u64,
}

fn (s: Square).area() u64 {
    return s.side * s.side
}

fn total(s: Shape) u64 {
    return s.area()
}

fn apply(x: u64, f: fn(u64) u64) u64 {
    return f(x)
}

fn twice(x: u64, k: u64) u64 {
    return apply(x, fn(y: u64) u64 {
        return y * 2 + k
    })
}

fn square(n: u64) u64 {
    return n * n
}

fn apply_io(x: u64, f: fn(u64, std::Io) u64, io: std::Io) u64 {
    return f(x, io)
}
''')
put('names/src/lib.test.kova', '''import std
import std::testing

test "closure" {
    testing::expect(twice(3, 1) == 7)
}

test "keyed" {
    var m = Map<Point, u64>.new()
    m->put(Point{ x: 1, y: 2 }, 3)
    testing::expect((m.get(Point{ x: 1, y: 2 }) ?? 0) == 3)
}

test "cloned" {
    var tags = List<String>.new()
    tags->push("a".clone())
    let n = Named{ name: "n".clone(), tags: own tags }
    let c: Named = n.clone()
    testing::expect(c.tags.len() == 1)
}

test "display" {
    testing::expect("${Point{ x: 1, y: 2 }}" == "Point{ x: 1, y: 2 }")
}

test "interface" {
    testing::expect(total(Square{ side: 3 }) == 9)
}

test "task" (sim: testing::World) {
    let io: std::Io = sim.io()
    let n: u64 = apply_io(5, fn(k: u64, io_task: std::Io) u64 {
        var parts = List<u64>.new()
        taskgroup (io_task) {
            parts->push(spawn square(k))
        }
        return parts[0]
    }, io)
    testing::expect(n == 25)
}
''')
named = dict.fromkeys(('closure', 'keyed', 'cloned', 'display', 'interface', 'task'), 'cached')
verdicts(run(cwd='names'), **dict.fromkeys(named, 'pass'))
verdicts(run(cwd='names'), **named)
additions = {
    'a function with an anonymous function': ('fn add(x: u64, f: fn(u64) u64) u64 {\n    return f(x)\n}\n\nfn added(x: u64) u64 {\n'
                                              '    return add(x, fn(y: u64) u64 {\n        return y + x\n    })\n}\n', 'testing::expect(added(2) == 4)'),
    'a test with an anonymous function': ('fn add(x: u64, f: fn(u64) u64) u64 {\n    return f(x)\n}\n',
                                          'let n = add(2, fn(y: u64) u64 {\n        return y + 2\n    })\n    testing::expect(n == 4)'),
    'a type': ('struct Added implements std::Equality, std::Hash {\n    a: u64,\n}\n\nfn added(x: u64) u64 {\n'
               '    return Added{ a: x }.a\n}\n', 'testing::expect(added(2) == 2)'),
    'an instance of a generic type': ('struct Pair<A, B> {\n    a: A,\n    b: B,\n}\n\nfn added(x: u64) u64 {\n'
                                      '    let p = Pair<u16, u8>{ a: 2, b: 3 }\n    return x + u64(p.a) + u64(p.b)\n}\n', 'testing::expect(added(2) == 7)'),
    'an implementation of an interface': ('interface Sized {\n    fn (s: Self).size() u64\n}\n\nstruct Crate implements Sized {\n    n: u64,\n}\n\n'
                                          'fn (b: Crate).size() u64 {\n    return b.n\n}\n\nfn measure(s: Sized) u64 {\n    return s.size()\n}\n\n'
                                          'fn added(x: u64) u64 {\n    return measure(Crate{ n: x })\n}\n', 'testing::expect(added(2) == 2)'),
}
for what, (code, body) in additions.items():
    lib = put('names/src/aaa.kova', 'import std\n\n' + code)
    tests = put('names/src/aaa.test.kova', f'import std::testing\n\ntest "added" {{\n    {body}\n}}\n')
    out = run(cwd='names')
    assert test_report(out) is not None and {r.name: r.status for r in test_report(out)[1]} == named | {'added': 'pass'}, (what, out)
    lib.unlink()
    tests.unlink()

print('test passes: names of closures, recipes, interface tables and tasks hold no running number')
