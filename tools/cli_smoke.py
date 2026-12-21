#!/usr/bin/env python3
"""One live item per CLI-output consumer, using the same entry points as the lanes."""

import argparse
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys

import check_docs
from checked_bodies import describe, differences, read, read_all
import core_check
import core_graphs
from incremental.holes import WIRE_TYPES
import target_cases
from kova_output import Summary, TestRow, build_output_flags, built_targets, replay_commands, test_report
from no_core_dumps import no_core_dumps

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'tools/gate'))
from chunks import diagnostic_only  # noqa: E402
from extras import benchmark  # noqa: E402


def package(path, source):
    (path / 'src').mkdir(parents=True)
    (path / 'kova.toml').write_text('name = "cli_smoke"\nversion = "0.1.0"\n')
    (path / 'src/smoke.test.kova').write_text(source)
    return path


def scoped_failure(kova, work):
    source = package(work / 'fixture', '''import std

enum Failure implements std::Error {
    Boom,
}

fn leaf() !Failure {
    return Failure.Boom
}

fn middle() !Failure {
    try leaf()
}

test "fails" {
    try middle()
}

test "not selected" {}
''')
    check = core_check.Check(kova, work / 'core')
    argv = [kova, 'test', '--name=fails', source]
    print('CLI smoke:', *argv, flush=True)
    tested = core_check.run_kova(argv, cwd=work, env=check.env, capture_output=True, timeout=30)
    check_failure(tested)
    return tested


def check_failure(tested):
    # Only the scope path and replay command vary. test_report accepts replay
    # only after the failure details, never between trace sites.
    expected = TestRow('FAIL', 'src/smoke.test.kova', 'fails', (
        '      an error left the test through the `try` at src/smoke.test.kova:16:5: Failure.Boom',
        '      error trace:',
        '        src/smoke.test.kova:8:12 in leaf (returned)',
        '        src/smoke.test.kova:12:5 in middle (try)',
        '        src/smoke.test.kova:16:5 in fails (try)',
    ))
    assert tested.returncode == 1 and tested.stderr == b'', tested
    assert tested.stdout.startswith(b'FAIL  ') and len(replay_commands(tested.stdout)) == 1, tested
    counts = Summary(total=1, passed=0, failed=1, cached=0, eligible=2)
    assert test_report(tested.stdout) == (counts, [expected]), tested


def measurement_layout(kova, work, env):
    source = work / 'layout.kova'
    source.write_text('pub fn main() u8 {\n    return 17\n}\n')
    exe = work / 'layout'
    clean = {k: v for k, v in env.items() if k != 'KOVA_INTERNAL_LAYOUT_SEED'}

    def build(**options):
        return subprocess.run([kova, 'build', '--out-dir=.', source], cwd=work, env=dict(clean, **options),
                              capture_output=True, timeout=30)

    build().check_returncode()
    plain = exe.read_bytes()
    build(KOVA_INTERNAL_LAYOUT_SEED='0').check_returncode()
    assert exe.read_bytes() == plain
    build(KOVA_INTERNAL_LAYOUT_SEED='1').check_returncode()
    assert exe.read_bytes() != plain
    assert subprocess.run([exe], cwd=work, timeout=10).returncode == 17
    bad = build(KOVA_INTERNAL_LAYOUT_SEED='oops')
    assert bad.returncode == 1 and bad.stderr == b'error: KOVA_INTERNAL_LAYOUT_SEED: `oops` is not a whole number\n', bad
    source.write_text('pub export fn answer() u8 {\n    return 17\n}\n')
    library = build(KOVA_INTERNAL_LAYOUT_SEED='oops')
    assert library.returncode == 1 and library.stderr == bad.stderr, library


def first_written_type(kova, work, env):
    # Removing the first spelling of C gives the unchanged later body a new
    # type-table write. Only main may still replay after the equal-width edit.
    original = '''struct C {
    value: u64,
}

struct D {
    value: u64,
}

fn first() u64 {
    let side: C = C{ value: 1 }
    return side.value
}

fn later() u64 {
    let side: C = C{ value: 3 }
    return side.value
}

pub fn main() {
    if first() + later() != 4 {
        panic("wrong sum")
    }
}
'''
    edited = original.replace('side: C = C', 'side: D = D', 1)
    for action in ('check', 'build'):
        root = work / f'first-written-{action}'
        command = [kova, action, '.']
        if action == 'build':
            command.append('--out-dir=out')

        def run(text, skipped=0, verified=0, cache='1'):
            (root / 'src').mkdir(parents=True)
            (root / 'kova.toml').write_text('name = "tiny"\nversion = "0.1.0"\n')
            source = root / 'src/main.kova'
            source.write_text(text)
            settings = dict(env, KOVA_CACHE=cache, KOVA_CACHE_VERIFY=str(int(verified > 0)),
                            XDG_CACHE_HOME=str(work / f'marks-{action}'), KOVA_INTERNAL_CACHE_STATS='1')
            result = subprocess.run(command, cwd=root, env=settings, capture_output=True, timeout=30)
            assert result.returncode == 0 and source.read_text() == text, result
            assert f' skipped {skipped} verified {verified} '.encode() in result.stderr, result
            errors = re.sub(rb'^(?:check summaries|native fragments): .*\n', b'', result.stderr, flags=re.M)
            product = (root / 'out/tiny').read_bytes() if action == 'build' else None
            shutil.rmtree(root)
            return result.stdout, errors, product

        assert run(original) == run(original, skipped=2)
        assert run(edited, cache='0') == run(edited, verified=1) == run(edited, skipped=1)


def standalone_install(kova, work, env):
    work.mkdir()
    clean = dict(PATH='/usr/bin', HOME=str(work), TMPDIR=str(work), LC_ALL='C')
    body = '\n'.join(['    if try process::executable(io) == "" {', '        panic("no executable")', '    }'])
    imports = 'import std\nimport std::process\n\n'
    (work / 'app.kova').write_text(imports + 'fn main(io: std::Io) !std::IoError {\n' + body + '\n}\n')
    (work / 'app.test.kova').write_text(imports + 'test "written" (io: std::Io) {\n' + body + '\n}\n')
    (work / 'pure.test.kova').write_text('test "pure" {}\n')

    def launch(exe, *args, refused=False, options=clean):
        result = subprocess.run([exe, *args], cwd=work, env=options, capture_output=True, timeout=30)
        if refused:
            assert result.returncode == 1 and b'reinstall Kova' in result.stderr, result
            assert b'cached' not in result.stdout, result
        else:
            assert result.returncode == 0, result

    launch(kova, 'build', '--out-dir=out', 'app.kova')
    launch(work / 'out/app')
    launch(kova, 'run', 'app.kova')
    launch(kova, 'test', 'app.test.kova')
    launch(kova, 'test', 'pure.test.kova')

    # Keep the original file pins. Never change the shared generation.
    stage = work / 'stage'
    runtime = stage / 'kova-runtime'
    runtime.mkdir(parents=True)
    shutil.copy2(kova, stage / 'kova')
    for item in kova.with_name('kova-runtime').iterdir():
        (runtime / item.name).symlink_to(item)
    moved = stage.rename(work / 'moved')
    alias = work / 'compiler'
    alias.symlink_to(moved / 'kova')
    # Neither the alias's sibling nor the first compiler on PATH owns this install.
    (work / 'kova-runtime').symlink_to(kova.with_name('kova-runtime'))
    clean['PATH'] = f'{kova.parent}:/usr/bin'
    moved.chmod(0o555)
    try:
        launch(alias, 'run', 'app.kova')
        launch(alias, 'test', 'pure.test.kova')
    finally:
        moved.chmod(0o755)
    runtime = moved / 'kova-runtime'
    library = next(runtime.glob('libkova-runtime-dev.*'))
    original = library.resolve()
    library.unlink()
    launch(alias, 'test', 'pure.test.kova', refused=True)
    library.write_bytes(original.read_bytes() + b'\0')
    launch(alias, 'test', 'pure.test.kova', refused=True)
    library.unlink()
    library.symlink_to(original)
    snapshot = runtime / 'snapshot'
    published = snapshot.resolve()
    snapshot.unlink()
    snapshot.mkdir()
    for item in published.iterdir():
        if item.name != 'driver':
            (snapshot / item.name).symlink_to(item)
    launch(alias, 'build', 'app.kova', refused=True)
    driver = (published / 'driver').read_bytes()
    for wrong in (bytes(32) + driver[32:], driver[:32] + bytes(32)):
        (snapshot / 'driver').write_bytes(wrong)
        launch(alias, 'build', 'app.kova', refused=True)
    runtime.rename(moved / 'absent')
    launch(alias, 'run', 'app.kova', refused=True)
    # A bare bootstrap compiler accepts an explicit kit. Even a dangling
    # sibling makes this an install instead, not a bootstrap compiler.
    launch(alias, 'run', 'app.kova', options=env)
    runtime.symlink_to('missing')
    launch(alias, 'run', 'app.kova', options=env, refused=True)
    runtime.unlink()
    runtime.symlink_to('absent')
    launch(alias, 'run', 'app.kova', options=env, refused=True)

    # A portable release uses content digests instead of local file pins.
    # Verify both selected and unused files, without touching the shared kit.
    import verify_switch
    release = work / 'release'
    assets = release / 'kova-runtime'
    shutil.copytree(kova.with_name('kova-runtime'), assets)
    exe = release / 'kova'
    shutil.copy2(kova, exe)
    snapshot = assets / 'snapshot'
    for name in ('seal', 'headers', 'runtime', 'sources'):
        (snapshot / name).unlink()
    (assets / 'commit').unlink(missing_ok=True)
    (assets / 'commit').write_text('0' * 40)
    verify_switch.pin_files(assets, snapshot, verify_switch.std_inputs(snapshot), distribution=True)
    launch(exe, 'verify')
    # A bare executable may borrow local pins, not a release's trust.
    bare = work / 'bare/kova'
    bare.parent.mkdir()
    shutil.copy2(exe, bare)
    external = dict(clean, KOVA_SELFHOST_RUNTIME_BIN=str(release),
                    KOVA_SELFHOST_STD_PREFIX=str(assets / 'std-prefix.image'),
                    KOVA_SELFHOST_STD_SNAPSHOT=(snapshot / 'seal').read_text(),
                    KOVA_SELFHOST_RUNTIME_ID=(assets / 'std.inputs').read_bytes()[:32].hex())
    launch(bare, '--version', options=external, refused=True)
    for file in (assets / 'std-prefix.image', assets / 'std-written.pack', assets / 'std-hosted.pack',
                 next(assets.glob('*/runtime-*.idx')), next(assets.glob('*/*.a')),
                 next(assets.glob('libkova-runtime-dev.*')), next(snapshot.rglob('*.kova')),
                 next(assets.rglob('*.h'))):
        original = file.read_bytes()
        file.chmod(0o644)
        file.write_bytes(original[:-1] + bytes([original[-1] ^ 1]))
        launch(exe, '--version')
        launch(exe, 'verify', refused=True)
        assert file.read_bytes() != original
        file.write_bytes(original)
    for name in ('snapshot/driver', 'std.inputs', 'std-prefix.image', 'std-written.pack'):
        file = assets / name
        original = file.read_bytes()
        file.chmod(0o644)
        file.write_bytes(bytes([original[0] ^ 1]) + original[1:])
        launch(exe, 'build', '--out-dir=out', 'app.kova', refused=True)
        file.write_bytes(original)
    # Layouts are consumed after checking, when constructing the executable.
    # Damage their row checks, not the frame: the source retry must not reuse
    # the failed image or its packs, even if checking already returned them.
    prefix = assets / 'std-prefix.image'
    original = prefix.read_bytes()
    damaged = bytearray(original)
    directory = 40 + 16 * len(list((snapshot / 'lib/std').rglob('c.h')))
    layouts = struct.unpack_from('<I', original, directory + 17 * 4)[0]
    count = struct.unpack_from('<I', original, layouts)[0]
    start = layouts + 4 * (count + 1)
    for i in range(count):
        damaged[start] ^= 1
        start = layouts + struct.unpack_from('<I', original, layouts + 4 * (i + 1))[0]
    prefix.write_bytes(damaged)
    launch(exe, 'build', '--out-dir=retry', 'app.kova', options=dict(clean, XDG_CACHE_HOME=str(work / 'retry-cache')))
    launch(work / 'retry/app')
    prefix.write_bytes(original)
    launch(exe, 'verify')


def packed_replay(kova, work, env):
    # Keep the compiler and source path fixed. Change only the private copy
    # of the installed pack, never the compiler's shared runtime directory.
    runtime = work / 'kova-runtime'
    runtime.mkdir(parents=True)
    compiler = work / 'kova'
    shutil.copy2(kova, compiler)
    pack = runtime / 'std-written.pack'
    assets = kova.with_name('kova-runtime')
    for asset in assets.iterdir():
        if asset.name != pack.name:
            (runtime / asset.name).symlink_to(asset)
    original = (assets / pack.name).read_bytes()
    pack.write_bytes(original)
    source = work / 'answer.kova'
    options = dict(env, XDG_CACHE_HOME=str(work / 'cache'), KOVA_INTERNAL_CACHE_STATS='1')
    if 'KOVA_SELFHOST_STD_SNAPSHOT' in env and 'KOVA_SELFHOST_STD_SOURCE' not in env:
        # A launch cannot splice the private copy into the pinned generation,
        # even though its runtime ID and all of its asset bytes match.
        source.write_text('fn main() {}\n')
        foreign = dict(options, KOVA_SELFHOST_RUNTIME_BIN=str(work),
                       KOVA_SELFHOST_STD_PREFIX=str(runtime / 'std-prefix.image'))
        result = subprocess.run([compiler, 'check', source], env=foreign, capture_output=True, timeout=30)
        assert result.returncode == 1 and b'mixed standard library installation' in result.stderr, result
        # Restore the pinned pack, but substitute just one hosted library.
        pack.unlink()
        pack.symlink_to(assets / pack.name)
        target = next(assets.glob('libkova-runtime-dev*'))
        staged = runtime / target.name
        staged.unlink()
        shutil.copy2(target, staged)
        result = subprocess.run([compiler, 'check', source], env=foreign, capture_output=True, timeout=30)
        assert result.returncode == 1 and b'mixed standard library installation' in result.stderr, result
        staged.unlink()
        staged.symlink_to(target)
        pack.unlink()
        pack.write_bytes(original)
        # Editing the pack in place is only supported in mutable mode.
        options['KOVA_SELFHOST_STD_SOURCE'] = str(assets / 'snapshot/lib/std')

    def build(value, verify=False, cache=True, *, before_main='', suffix='', scale=2):
        source.write_text(f'''import std
import std::stdout

fn answer() std::Duration {{
    return {value}ns
}}

fn twice() std::Duration {{
    return answer().scaled(2.0)
}}

fn tick(d: std::Duration) std::Duration {{
    return d + 1ns
}}

{before_main}fn main(io: std::Io) !std::IoError {{
    try stdout::print("${{tick(twice())}}\\n", io)
}}
{suffix}''')
        settings = dict(options, KOVA_CACHE=str(int(cache)), KOVA_CACHE_VERIFY=str(int(verify)))
        result = subprocess.run([compiler, 'build', '--out-dir=out', source.name], cwd=work,
                                env=settings, capture_output=True, timeout=30)
        assert result.returncode == 0, result
        product = work / 'out/answer'
        assert subprocess.check_output([product], timeout=10) == f'{value * scale + 1}ns\n'.encode()
        stats = re.search(rb'native fragments: probes \d+ early (\d+) verified (\d+)', result.stderr)
        assert bool(stats) == cache, result
        return product.read_bytes(), tuple(map(int, stats.groups())) if stats else (0, 0)

    cold, hits = build(21)
    assert hits == (0, 0)
    warm, (early, verified) = build(21)
    # answer, twice (a symbolic call to packed scaled) and main replay.
    # tick inlines the std operator and must be lowered again.
    assert warm == cold and early == 3 and not verified
    assert build(21, verify=True) == (cold, (0, early))
    edited, _ = build(22, cache=False)
    assert edited != cold and build(22) == (edited, (early - 1, 0))
    assert build(22, verify=True) == (edited, (0, early))

    # A new declaration changes the slot dictionary, not the symbolic
    # fragments. Moving main, in contrast, must refresh its absolute sites.
    for changes, kept in [({'suffix': '\nfn extra() u8 {\n    return 1\n}\n'}, early),
                          ({'before_main': '// A new source line.\n'}, early - 1)]:
        fresh, _ = build(22, cache=False, **changes)
        assert build(22, verify=True, **changes) == (fresh, (0, kept))
        assert build(22, **changes) == (fresh, (early, 0))

    # An unused trailing byte keeps every record intact under the same
    # stamp. A hosted stamp instead forces fallback to source.
    pack.write_bytes(original[:32] + (len(original) + 1).to_bytes(4, 'little') + original[36:] + b'\0')
    assert build(22) == (edited, (0, 0))
    assert build(22) == (edited, (early, 0))
    # Change just that byte, keeping the file identity, size and mtime.
    before = pack.stat()
    with pack.open('r+b') as f:
        f.seek(-1, os.SEEK_END)
        f.write(b'\x01')
    os.utime(pack, ns=(before.st_atime_ns, before.st_mtime_ns))
    assert build(22) == (edited, (0, 0))
    pack.unlink()
    unpacked = build(22, cache=False)
    assert unpacked[0] != edited
    for invalid in ((runtime / 'std-hosted.pack').read_bytes(), original[:-1]):
        pack.write_bytes(invalid)
        assert build(22)[0] == unpacked[0]
    pack.write_bytes(original)
    assert build(22) == (edited, (early, 0))

    # Same function identity and signature, different live implementation.
    # Neither the restored pack nor warm native fragments may supply scaled.
    live = work / 'std'
    shutil.copytree(options.get('KOVA_SELFHOST_STD_SOURCE', ROOT / 'lib/std'), live)
    duration = live / 'duration.kova'
    duration.chmod(0o644)
    duration.write_text(duration.read_text().replace('f64(d.nanos) * k', 'f64(d.nanos) * (k + 1.0)'))
    options['KOVA_SELFHOST_STD_SOURCE'] = str(live)
    build(22, scale=3)


def generated_replay(kova, work, env):
    # Adding slot_0 forces fresh locals in both generated deserializers.
    # The executable includes their source locations, not just their behavior.
    work.mkdir()
    source = work / 'wire.kova'
    source.write_text(WIRE_TYPES + '''
fn main() u8 {
    let text: String!serde::SerializeError = json::serialize(Page<Line>{ item: Line{ qty: 2 } })
    if text.error != null {
        return 1
    }
    let page: Page<Line>!serde::DocumentError = json::deserialize<Page<Line>>(own text)
    if page.error != null {
        return 2
    }
    if page.item.qty != 2 {
        panic("wrong quantity")
    }
    return 0
}
''')

    def build(cache, verify=False):
        settings = dict(env, XDG_CACHE_HOME=str(work / 'cache'), KOVA_INTERNAL_CACHE_STATS='1',
                        KOVA_CACHE=str(int(cache)), KOVA_CACHE_VERIFY=str(int(verify)))
        result = subprocess.run([kova, 'build', '--out-dir=out', source.name], cwd=work,
                                env=settings, capture_output=True, timeout=30)
        assert result.returncode == 0, result
        stats = re.search(rb'native fragments: probes \d+ early (\d+) verified (\d+) written (\d+)', result.stderr)
        assert bool(stats) == cache, result
        return (work / 'out/wire').read_bytes(), tuple(map(int, stats.groups())) if stats else None

    _, (_, _, written) = build(True)
    source.write_text(source.read_text() + '\npub fn slot_0() u32 {\n    return 1\n}\n')
    fresh, _ = build(False)
    assert written > 2
    assert build(True) == (fresh, (written - 2, 0, 2))
    assert build(True, verify=True) == (fresh, (0, written, 0))


def test_selection(kova, work, env):
    source = package(work / 'selection', 'test "first" {\n    panic("outside selection")\n}\n')
    for name, contents in {
        'src/a/one.test.kova': 'test "first" {}\n\ntest "broken" {\n    panic("selected failure")\n}\n',
        'src/b/two.test.kova': 'test "second" {}\n\ntest "first" {}\n',
        # An unrelated program with no main must not enter a focused catalog.
        'cmd/unfinished/main.test.kova': 'test "first" {}\n',
        'cmd/tool/main.kova': 'fn main() {}\n',
        'cmd/tool/main.test.kova': 'test "first" {}\n',
    }.items():
        (source / name).parent.mkdir(parents=True, exist_ok=True)
        (source / name).write_text(contents)

    def invoke(*args, code=0):
        p = subprocess.run([kova, 'test', *args], cwd=source, env=env, capture_output=True, text=True, timeout=30)
        assert p.returncode == code, p
        return p

    env = dict(env, KOVA_TEST_FRESH='0', KOVA_CACHE='1')
    paths = ['src/b', 'src/a/one.test.kova', 'src/a', 'src/b']
    names = ['--name=second', '--name=first', '--name=first']
    expected = [('src/a/one.test.kova', 'first'), ('src/b/two.test.kova', 'second'), ('src/b/two.test.kova', 'first')]
    assert invoke('--list', *paths, *names).stdout == ''.join(f'{file}: {name}\n' for file, name in expected)
    counts, rows = test_report(invoke(*names, *paths).stdout)
    assert counts.eligible == 4 and [(row.file, row.name) for row in rows] == expected, (counts, rows)
    _, reused = test_report(invoke('cmd/tool', 'src/a', '--name=first').stdout)
    assert {row.file: row.status for row in reused} == {
        'src/a/one.test.kova': 'cached', 'cmd/tool/main.test.kova': 'pass'}, reused
    failure = invoke('--no-cache', *paths, '--name=broken', '--name=second', code=1)
    _, rows = test_report(failure.stdout)
    assert [(row.status, row.file, row.name) for row in rows] == [
        ('FAIL', 'src/a/one.test.kova', 'broken'), ('pass', 'src/b/two.test.kova', 'second')], failure
    assert invoke('cmd/tool', 'src/a', '--list', '--name=first').stdout == (
        'cmd/tool/main.test.kova: first\nsrc/a/one.test.kova: first\n')
    for args, hint in [([*paths, *names, '--name=missing'], 'missing'), (['src/a', 'src/b', '--name=second'], 'src/a'),
                       (['src/a', 'src/missing'], 'src/missing'), (['src/a', '../fixture'], 'same package')]:
        p = invoke('--list', *args, code=1)
        assert not p.stdout and hint in p.stderr, p


def soundness(kova, work, env, tested):
    # Reuse the live scoped failure to exercise the verdict readers, plus a real rejected check.
    sys.path.insert(0, str(ROOT / 'tools/soundness'))
    import driver
    import fuzz
    import packs
    import value_fuzz

    rc, out = tested.returncode, tested.stdout.decode()
    assert driver.run_result(rc, out, '') == 'fail', tested
    label = 'src/smoke.test.kova "fails"'
    assert packs.classify(rc, out, '', [label]) == {label: 'fail'}, tested
    assert fuzz.classify(rc, out) == ('error', False), tested
    assert value_fuzz.signature(rc, out, 'test') == 'error', tested
    rc, codes, out = driver.single_check(kova, work / 'docs', env, 10, driver.Stop(10))
    assert rc == 1 and 'syntax' in codes, (rc, codes, out)


def acceptance(kova, work):
    # The trace lane needs strace; validate its test verdict on hosts without it too.
    sys.path.insert(0, str(ROOT / 'bench'))
    import native_accept

    source = shutil.copytree(native_accept.CASES['hello'], work / 'hello')
    assert not diagnostic_only(source), source
    tests = native_accept.case_tests('hello')
    if tracer := shutil.which('strace'):
        scratch = work / 'acceptance'
        scratch.mkdir()
        suite = native_accept.Acceptance(scratch, kova, tracer, native_accept.executable('readelf'), ())
        suite.action(source, 'test', tests=tests, std_source=os.environ.get('KOVA_SELFHOST_STD_SOURCE', str(ROOT / 'lib/std')))
        assert suite.verdicts == ['pass'], suite.verdicts
    else:
        tested = core_check.run_kova([kova, 'test', source], cwd=work, capture_output=True, timeout=30)
        native_accept.test_labels(tested.returncode, tested.stdout, tested.stderr, tests)


def c_summary_history(kova, work, env):
    # The first access installs the macro field. The second can replay only
    # while that installation is unchanged, even at the same field ordinal.
    (work / 'src').mkdir(parents=True)
    (work / 'kova.toml').write_text('name = "pairs"\nversion = "0.1.0"\n')
    header = '''#include <stdint.h>
typedef struct { int32_t x; int32_t y; } Pair;
static inline Pair pair(void) { return (Pair){2,3}; }
#define z x
#define w y
'''
    source = '''import c

fn first(p: c::Pair) i32 {
    return p.z
}

fn second(q: c::Pair) i32 {
    return q.z
}

#c(never_blocks)
fn main() {
    if first(c::pair()) + second(c::pair()) < 0 {
        panic("bad pair")
    }
}
'''
    options = dict(env, KOVA_CACHE='1', KOVA_INTERNAL_CACHE_STATS='1')

    def run(field, settings):
        (work / 'src/main.kova').write_text(source.replace('p.z', f'p.{field}'))
        result = subprocess.run([kova, 'check', work], env=settings, capture_output=True, text=True, timeout=30)
        assert result.returncode == 0, (field, result)
        return result

    def check(field, hits, verified):
        for verify in (False, True):
            result = run(field, dict(options, KOVA_CACHE_VERIFY=str(int(verify))))
            expected = f'skipped 0 verified {verified}' if verify else f'skipped {hits} verified 0'
            assert expected in result.stderr, (field, verify, result)

    (work / 'c.h').write_text(header)
    check('z', 0, 1)
    check('z', 1, 1)
    check('y', 0, 1)  # second now installs z itself
    check('w', 0, 0)  # two distinct macros, both readers install fields
    (work / 'c.h').write_text(header.replace('z x', 'z y'))
    check('z', 0, 1)

    # A returned record carries its header into a file without import c.
    # Only second has a key that includes the installation.
    (work / 'src/reader.kova').write_text('fn read() i32 {\n    return make().z\n}\n')
    source = source.replace('fn main()', '''fn make() c::Pair {
    return c::pair()
}

#c(never_blocks)
fn main()''').replace(' < 0', ' + read() < 0')
    check('z', 0, 1)
    check('z', 1, 1)

    # Let read install z itself, first by removing the earlier uses and
    # then by checking read before the importing file.
    def cross_file(field, readers):
        run(field, dict(env, KOVA_CACHE='0'))
        check(field, 0, readers)
        check(field, readers, readers)

    source = source.replace('q.z', 'q.y')
    cross_file('z', 1)
    cross_file('y', 2)
    (work / 'src/reader.kova').rename(work / 'src/early.kova')
    cross_file('z', 2)

    # A named record has the same C spelling across checkouts. Anonymous
    # typedefs can include the absolute path in the C reader's spelling.
    (work / 'c.h').write_text(header.replace('struct {', 'struct Pair {'))
    check('z', 0, 2)
    work = shutil.copytree(work, work.with_name(work.name + '-copy'))
    check('z', 2, 2)

    # A changed layout in the second checkout must invalidate its readers.
    named = (work / 'c.h').read_text()
    (work / 'c.h').write_text(named.replace('int32_t x; int32_t y;', 'int32_t y; int32_t x;'))
    cross_file('z', 2)


def shared_header(kova, work, env):
    for name in ('app', 'helper'):
        root = work / name
        (root / 'src').mkdir(parents=True)
        deps = '\n[deps]\nhelper = { path = "../helper" }\n' if name == 'app' else ''
        (root / 'kova.toml').write_text(f'name = "{name}"\nversion = "0.1.0"\n' + deps)
        (root / 'c.h').write_text('enum { CODE = 3 };\n')
    rate = 'fn rate() u8 {\n    return u8(c::CODE)\n}\n'
    (work / 'helper/src/helper.kova').write_text('import c\n\npub ' + rate)
    (work / 'app/src/main.kova').write_text('import c\nimport helper\n\n' + rate + '''
fn main() u8 {
    return rate() + helper::rate()
}
''')
    options = dict(env, KOVA_CACHE='1', KOVA_CACHE_VERIFY='0', KOVA_INTERNAL_CACHE_STATS='1',
                   XDG_CACHE_HOME=str(work / 'cache'))

    def check(stats):
        result = subprocess.run([kova, 'check', 'app'], cwd=work, env=options, capture_output=True, timeout=30)
        assert result.returncode == 0 and stats in result.stderr, result

    check(b'probes 2 skipped 0')
    check(b'probes 2 skipped 2')
    # Equal contents are safe, but interning by real path can now unify owners.
    header = work / 'helper/c.h'
    header.unlink()
    header.symlink_to('../app/c.h')
    check(b'probes 0 skipped 0')


def replay_diagnostics(kova, work, env):
    work.mkdir()
    source = '''import std

fn first() u8 {
    return 1
}

fn main() u8 {
    return id(first())
}

fn id<T: std::Clone>(x: own T) T {
    return x
}
'''

    def build(text, cache):
        (work / 'main.kova').write_text(text)
        options = dict(env, XDG_CACHE_HOME=str(work / 'cache'), KOVA_INTERNAL_CACHE_STATS='1',
                       KOVA_CACHE=str(int(cache)), KOVA_CACHE_VERIFY='0')
        return subprocess.run([kova, 'build', 'main.kova'], cwd=work, env=options, capture_output=True, timeout=30)

    def diagnostics(result):
        return re.sub(rb'^check summaries: .*\n', b'', result.stderr, flags=re.M)

    prime = build(source, True)
    assert prime.returncode == 0, prime
    moved = source.replace('fn main', '// Moved.\nfn main').replace('id(first())', 'id(missing())')
    # Changing `id`'s bound re-checks its caller `main`; `first` does not depend on it.
    for text, location, hits in [(source.replace('Clone', 'Error'), b'8:12: error[unmet-constraint]', 1),
                                 (moved, b'9:15: error[unknown-function]', 1)]:
        warm, cold = build(text, True), build(text, False)
        assert warm.returncode == cold.returncode == 1 and location in warm.stderr, (warm, cold)
        assert f'skipped {hits} verified 0'.encode() in warm.stderr, warm
        assert diagnostics(warm) == diagnostics(cold), (warm, cold)


def dump_cache_controls(kova, work, env):
    shutil.copyfile(ROOT / 'tools/incremental/outside_read.kova', work / 'main.kova')
    dump = work / 'results.tsv'
    # Both bodies read Reader. With its roots removed, a full audit must
    # fail, while the ordinary sample should pick neither body.
    options = dict(env, KOVA_CACHE='1', KOVA_CACHE_VERIFY='0', KOVA_INTERNAL_CONTAIN='0',
                   KOVA_INTERNAL_CACHE_STATS='1', KOVA_INTERNAL_SPAN_STATS='1',
                   KOVA_INTERNAL_CONTAIN_NO_ROOTS='1', KOVA_INTERNAL_CONTAIN_SAMPLE='1000000007')
    for name in ('KOVA_INTERNAL_RESULT_HASHES_ONLY', 'KOVA_INTERNAL_RESULT_HASHES', 'KOVA_INTERNAL_CHECKED_BODIES'):
        options.pop(name, None)
    observers = {'KOVA_INTERNAL_RESULT_HASHES': str(dump), 'KOVA_INTERNAL_CHECKED_BODIES': str(work / 'cache-bodies.tsv')}

    def invoke(cache, **switches):
        return subprocess.run([kova, 'run', 'main.kova'], cwd=work,
                              env=dict(options, XDG_CACHE_HOME=str(work / cache), **switches),
                              capture_output=True, timeout=30)

    rows = None
    for world, fragments in [(b'new', b'0 hit 2 written'), (b'exact', b'2 hit 0 written')]:
        plain = invoke('plain-cache')
        assert plain.returncode == 0, plain
        if world == b'new':
            cold_result = (plain.returncode, plain.stdout, plain.stderr)
        for switch, path in observers.items():
            observed = invoke(switch, **{switch: path})
            assert (plain.returncode, plain.stdout, plain.stderr) == (observed.returncode, observed.stdout, observed.stderr), (plain, observed)
            assert Path(path).stat().st_size > 0, path
        assert b'package world: ' + world in plain.stderr and b'fragments ' + fragments in plain.stderr, plain
        if world == b'exact':
            assert b'span hits: stat=1 content=0' in plain.stderr, plain
        current = [line for line in dump.read_bytes().splitlines() if line.startswith((b'check\t', b'frag\t'))]
        assert any(line.startswith(b'check\t') for line in current) and any(line.startswith(b'frag\t') for line in current), current
        assert rows is None or current == rows, (rows, current)
        rows = current

    missing = invoke('unwritable-dump-cache', KOVA_INTERNAL_RESULT_HASHES=str(work / 'missing' / dump.name))
    assert (missing.returncode, missing.stdout, missing.stderr) == cold_result, missing

    for audit in ('KOVA_INTERNAL_CONTAIN', 'KOVA_CACHE_VERIFY'):
        plain = invoke(audit, **{audit: '1'})
        observed = invoke(audit + '-dump', **{audit: '1'}, **observers)
        assert plain.returncode == observed.returncode == 2, (plain, observed)
        assert (plain.stdout, plain.stderr) == (observed.stdout, observed.stderr), (plain, observed)
        assert b'outside the key' in plain.stderr and b'fragments 0 hit 0 written' in plain.stderr, plain

    # A rejected input can stop before the checker opens any body.
    rejected = subprocess.run([kova, 'check', 'absent.kova'], cwd=work,
                              env=dict(options, KOVA_INTERNAL_CONTAIN='1', KOVA_INTERNAL_RESULT_HASHES=str(dump)),
                              capture_output=True, timeout=30)
    assert rejected.returncode == 1 and b'contain\t0\t0' in dump.read_bytes().splitlines(), rejected


def dump_test_cache(kova, work, env):
    source = work / 'pass-cache.test.kova'
    source.write_text('test "pure" {}\n')
    options = dict(env, KOVA_CACHE='1', KOVA_TEST_FRESH='0', KOVA_INTERNAL_CACHE_STATS='1',
                   KOVA_INTERNAL_SPAN_STATS='1', KOVA_INTERNAL_STD_PACK_STATS='1')
    results = {'KOVA_INTERNAL_RESULT_HASHES': str(work / 'pass-results.tsv')}
    receipts = {'KOVA_INTERNAL_CHECKED_BODIES': str(work / 'pass-bodies.tsv')}
    all_fragments = {'KOVA_INTERNAL_RESULT_HASHES_ALL': '1'}
    prefix = {'KOVA_INTERNAL_STD_PREFIX_DIFF': '1'}
    pack = {'KOVA_INTERNAL_STD_PACK_DIFF': '1'}
    graph_path = work / 'pass-graphs.tsv'
    graphs = {'KOVA_INTERNAL_CORE_GRAPHS': str(graph_path)}
    placement = work / 'pass-placement'
    placement.mkdir()
    switches = (results, receipts, all_fragments, {'KOVA_INTERNAL_RESULT_HASHES_ONLY': '1'},
                dict(results, **all_fragments), dict(results, **prefix), dict(results, **pack), graphs,
                {'KOVA_INTERNAL_IMAGE_PLACEMENT': str(placement)})
    for extra in switches:
        for name in extra:
            options.pop(name, None)

    def invoke(cache, extra):
        return subprocess.run([kova, 'test', source.name], cwd=work,
                              env=dict(options, XDG_CACHE_HOME=str(work / cache), **extra),
                              capture_output=True, timeout=30)

    for expected in (b'pass  ', b'cached  '):
        plain = invoke('pass-plain', {})
        assert plain.returncode == 0 and plain.stdout.startswith(expected), plain
        for i, extra in enumerate(switches):
            result = invoke(f'pass-{i}', extra)
            assert (result.returncode, result.stdout, result.stderr) == (plain.returncode, plain.stdout, plain.stderr), (plain, result)
        # Pass reuse happens after the image has been assembled from cached fragments.
        assert core_graphs.read(graph_path.read_bytes())
        graph_path.unlink()
        assert sorted(p.name for p in placement.iterdir()) == (
            ['test-server.tsv'] if expected == b'pass  ' else [])
        for receipt in placement.iterdir():
            receipt.unlink()


def written_test_environment(kova, work, env):
    # Written tests bypass the hosted helper, which normally strips recorders.
    work.mkdir()
    source = work / 'written.test.kova'
    source.write_text('''import std
import std::env
import std::process

test "written environment" (io: std::Io) {
    if try process::executable(io) == "" {
        panic("missing executable")
    }
    if env::get("KOVA_INTERNAL_IMAGE_PLACEMENT_NOTE", io) != "ordinary value" {
        panic("missing user variable")
    }
    if env::get("KOVA_INTERNAL_IMAGE_PLACEMENT", io) != null {
        panic("leaked recorder")
    }
}
''')
    placement = work / 'placement'
    placement.mkdir()
    settings = dict(env, KOVA_INTERNAL_IMAGE_PLACEMENT_NOTE='ordinary value',
                    KOVA_INTERNAL_IMAGE_PLACEMENT=str(placement))
    result = subprocess.run([kova, 'test', source.name], cwd=work, env=settings, capture_output=True, timeout=30)
    assert result.returncode == 0 and result.stdout.startswith(b'pass  '), result
    assert not list(placement.iterdir())


def recorder_environment(kova, work, env):
    work.mkdir()
    placement = work / 'placement'
    placement.mkdir()
    bodies = work / 'checked.tsv'
    options = {name: env[name] for name in ('PATH', 'TMPDIR', 'XDG_CACHE_HOME')}
    options.update(KOVA_TEST_FRESH='1', LC_ALL='C', KOVA_INTERNAL_IMAGE_PLACEMENT_NOTE='ordinary value')
    recording = dict(options, KOVA_INTERNAL_IMAGE_PLACEMENT=str(placement),
                     KOVA_INTERNAL_CHECKED_BODIES=str(bodies))
    for route in ('written', 'hosted'):
        imports = 'import std\nimport std::env\n'
        setup = ''
        if route == 'written':
            # Reading its own executable forces a written launch for either command.
            imports += 'import std::process\n'
            setup = '    if try process::executable(io) == "" {\n        panic("missing executable")\n    }\n'
        for cmd in ('run', 'test'):
            name = f'{route}.test.kova' if cmd == 'test' else f'{route}.kova'
            entry = 'test "environment" (io: std::Io)' if cmd == 'test' else 'fn main(io: std::Io) !std::IoError'
            (work / name).write_text(imports + '\n' + entry + ' {\n' + setup + '''    let vars: Map<String, String> = env::all(io)
    for e in vars.entries() {
        let line = "${e.key}=${e.value}"
        debug_print(line)
    }
}
''')
            launches = [([], [])]
            if route == 'hosted':
                launches = [([], ['program.tsv' if cmd == 'run' else 'test-server.tsv'])]
                if cmd == 'test':
                    launches.append((['--internal-test-timeout=30'], ['test-helper']))
            for flags, expected in launches:
                argv = [kova, cmd, *flags, name]
                plain, recorded = [subprocess.run(argv, cwd=work, env=e, capture_output=True, timeout=30)
                                   for e in (options, recording)]
                assert plain.returncode == recorded.returncode == 0, (plain, recorded)
                assert (plain.stdout, plain.stderr) == (recorded.stdout, recorded.stderr), (plain, recorded)
                assert b'KOVA_INTERNAL_IMAGE_PLACEMENT_NOTE=ordinary value' in plain.stdout + plain.stderr, plain
                images = sorted(p.name for p in placement.iterdir())
                if expected == ['test-helper']:
                    assert len(images) == 1 and re.fullmatch(r'test-[0-9a-f]{32}\.tsv', images[0]), images
                else:
                    assert images == expected, images
                assert read(bodies.read_bytes())[1]
                bodies.unlink()
                for receipt in placement.iterdir():
                    receipt.unlink()


def candidate_receipts(kova, work, env):
    work.mkdir()
    source = work / 'main.kova'
    source.write_text('fn main() {}\n')
    reached = work / 'reach.kova'
    reached.write_text('''import std::ascii
import std::math

fn main() {
    if !ascii::is_hex_digit('5') || math::min(u32(2), u32(3)) == 0 {
        panic("wrong result")
    }
}
''')
    late = work / 'late.kova'
    late.write_text('''import std::ascii

#c(never_blocks)
fn hex(b: u8) bool {
    return ascii::is_hex_digit(b)
}

fn main() {}
''')
    # The loop counter must be renamed because a later local uses i. Its
    # rejected header leaves a checked tree; the skipped statement does not.
    (work / 'recovery.kova').write_text('''pub fn first_pass(n: usize) usize {
    for var i: usize = 0; i < n; i += 2 {
        return i
    }
    let i: usize = 9
    return i
}

fn main() {
    @
}
''')
    shutil.copytree(ROOT / 'tests/cases/modules/err_import_apply', work / 'imports')
    shutil.copytree(ROOT / 'tests/cases/control-flow/dev_loop_counter_scope', work / 'counters')
    broken = package(work / 'broken', 'test "example" {}\n')
    with (broken / 'kova.toml').open('a') as manifest:
        manifest.write('\n[deps]\nsample = { path = "../absent" }\n')
    header = b'checked-bodies\t3\n'
    cache = work.parent / 'precheck-cache'
    options = dict(env, KOVA_CACHE='1', XDG_CACHE_HOME=str(cache))

    def files():
        return {p.relative_to(work): p.read_bytes() for p in work.rglob('*') if p.is_file()}

    original = files()

    def observe(status, *args, private_retry=False):
        # Same input paths and cold cache, with no observer, a fresh file,
        # and an unwritable destination. Include cache stats in the streams.
        dump = work.parent / ('-'.join(args) + '.tsv')
        missing = work.parent / 'missing' / dump.name
        assert not dump.exists() and not missing.parent.exists()
        paired = dump.with_suffix('.paired')
        hashes = dump.with_suffix('.results')
        results = []
        destinations = [None, dump, missing]
        if private_retry:
            assert not paired.exists() and not hashes.exists()
            destinations.append(paired)
        for dest in destinations:
            if cache.exists():
                shutil.rmtree(cache)
            settings = options.copy()
            if args[0] != 'test':
                settings['KOVA_INTERNAL_CACHE_STATS'] = '1'
            if dest is not None:
                settings['KOVA_INTERNAL_CHECKED_BODIES'] = str(dest)
            if dest == paired:
                settings['KOVA_INTERNAL_RESULT_HASHES'] = str(hashes)
            run = subprocess.run([kova, *args], cwd=work, env=settings, capture_output=True, timeout=30)
            assert run.returncode == status and files() == original, run
            results.append((run.stdout, run.stderr))
        assert all(result == results[0] for result in results), (args, results)
        assert not missing.exists() and dump.is_file(), args
        if private_retry:
            # Collecting pending edits rechecks the erroneous package. That
            # private check is not another command attempt.
            assert hashes.read_bytes() and paired.read_bytes() == dump.read_bytes()
        return dump.read_bytes()

    for command in ('check', 'build', 'run', 'test'):
        assert observe(2, command, '--unknown-option') == header
        assert observe(1, command, 'missing.kova') == header
        assert observe(1, command, 'broken') == header
    for command in ('run', 'test'):
        assert observe(2, command, '--target=macos-arm64', source.name) == header
    assert observe(0, 'check', '--internal-format-probe', 'broken') == header
    lanes, bodies, events = read(observe(0, 'check', '--internal-format-probe', source.name))
    assert list(lanes) == [0] and lanes[0][:5] == ['linux-x86_64', 'fast', 'false', 'all', 'false']
    assert lanes[0][6:] == ['1', '1', '0', '0', '0', '0', '2', '0']
    key = (0, b'root'.hex(), b'main.kova'.hex(), '0', '12', 'function', 'ordinary')
    assert list(bodies) == [key] and bodies[key][0] == 'checked'
    assert [value != '-' for value in bodies[key][1:]] == [True, True, False, True, False, True]
    label = 'lane 0 root:main.kova[0,12) function ordinary'
    assert [event[:3] for event in events.values()] == [
        [label, 'types_published', 'published'], [label, 'resolve', 'walked']]

    installed_receipt(observe(0, 'check', '--no-cache', reached.name))
    missing_import_lanes(observe(1, 'check', '--no-cache', 'imports', private_retry=True), apply=False)
    loop_recovery(observe(1, 'build', '--no-cache', 'recovery.kova'))
    loop_counters(observe(1, 'check', '--no-cache', 'counters'))

    # main never calls hex. Only C mark validation can load these two
    # declarations, after both package bodies resolve, without a retry.
    lanes, bodies, events = read(observe(1, 'check', '--no-cache', late.name))
    marked = (0, b'root'.hex(), b'late.kova'.hex(), '36', '92', 'function', 'ordinary')
    main = (0, b'root'.hex(), b'late.kova'.hex(), '94', '106', 'function', 'ordinary')
    digit = std_key('ascii', 'is_hex_digit')
    helper = std_key('ascii', 'hex_value')
    assert list(lanes) == [0] and lanes[0][6:] == ['4', '4', '0', '0', '0', '0', '8', '0']
    assert list(bodies) == [marked, main, digit, helper]
    assert all(row[0] == 'checked' for row in bodies.values())
    assert [event[:3] for event in events.values()] == [
        [describe(marked), 'types_published', 'published'],
        [describe(main), 'types_published', 'published'],
        [describe(main), 'resolve', 'walked'],
        [describe(marked), 'resolve', 'walked'],
        [describe(digit), 'publish', 'published'],
        [describe(digit), 'resolve', 'walked'],
        [describe(helper), 'publish', 'published'],
        [describe(helper), 'resolve', 'walked']]


def std_key(module, name, kind='ordinary'):
    # Read the spans from the declarations, not the compiler's output.
    path = f'{module}/{module}.kova'
    text = (ROOT / 'lib/std' / path).read_bytes()
    start = text.index(f'fn {name}'.encode())
    end = text.index(b'\n}', start) + 2
    return (0, b'std'.hex(), path.encode().hex(), str(start), str(end), 'function', kind)


def installed_receipt(data):
    caller = (0, b'root'.hex(), b'reach.kova'.hex(), '36', '154', 'function', 'ordinary')
    digit = std_key('ascii', 'is_hex_digit')
    helper = std_key('ascii', 'hex_value')
    template = std_key('math', 'min', 'template')
    concrete = std_key('math', 'min', 'concrete' + b'1:B3:u32'.hex())
    lanes, bodies, events = read(data)
    assert list(lanes) == [0] and lanes[0][6:] == ['5', '4', '1', '0', '0', '0', '9', '0']
    assert list(bodies) == [caller, digit, helper, concrete, template]
    assert bodies[concrete] == ['validated'] + ['-'] * 6
    assert bodies[caller][0] == 'checked'
    for key in (digit, helper, template):
        assert bodies[key][0] == 'checked' and '-' not in bodies[key][1:]
    # Calls are popped last first; the helper is reached through is_hex_digit.
    # Ordinary slots resolve before the caller, concrete instances after it.
    assert [event[:3] for event in events.values()] == [
        [describe(caller), 'types_published', 'published'],
        [describe(template), 'publish', 'published'],
        [describe(digit), 'publish', 'published'],
        [describe(helper), 'publish', 'published'],
        [describe(digit), 'resolve', 'walked'],
        [describe(helper), 'resolve', 'walked'],
        [describe(concrete), 'discover', 'discovered'],
        [describe(caller), 'resolve', 'walked'],
        [describe(concrete), 'resolve', 'walked']]


EMPTY_EDITS = 'af1349b9f5f9a1a6a0404dea36dcc949'


def loop_recovery(data):
    lanes, bodies, events, cache = read_all(data)
    assert not cache and lanes == {0: [target_cases.host_target(), 'fast', 'true', 'all', 'false',
                                      'b7d1a76860ea3db5eeff905cb22b5a3e', '2', '1', '1', '0', '0', '0', '5', '0']}
    main = 'lane 0 root:recovery.kova[138,157) function ordinary'
    loop = 'lane 0 root:recovery.kova[4,136) function ordinary'
    assert list(map(describe, bodies)) == [main, loop]
    incomplete, recovered = bodies.values()
    assert incomplete == ['incomplete'] + ['-'] * 6
    # The header edit belongs to the parser, not the body check. The tree
    # has types, nodes and edges but no sealed occurrences or facts.
    assert recovered[0] == 'checked' and recovered[-1] == EMPTY_EDITS
    assert [field != '-' for field in recovered[1:-1]] == [True, True, False, True, False]
    assert [event[:3] for event in events.values()] == [
        [loop, 'types_published', 'published'],
        [main, 'resolve', 'walked'], [main, 'publish', 'published'],
        [loop, 'resolve', 'walked'], [loop, 'publish', 'published']]
    assert events[0, 1][-1] == '436ec2265c465c1309bf8ae129ed188a'  # length-prefixed "body"


def loop_counters(data):
    lanes, bodies, events, cache = read_all(data)
    assert not cache and lanes == {0: [target_cases.host_target(), 'fast', 'false', 'all', 'false',
                                      'c8f0674024758fd40fcab0920016bf0f', '14', '12', '2', '0', '0', '0', '26', '0']}
    # All ten declarations survive, including nested loops and calls to
    # testing::expect. Parser fixes do not enter the body edit stream.
    spans = {
        'main': [(328, 484), (561, 772), (778, 962), (1043, 1232), (1280, 1536),
                 (1542, 1674), (1680, 1824), (1830, 2025)],
        'words': [(155, 356), (362, 549)],
    }
    roots = [f'lane 0 root:src/{file}.kova[{start},{end}) function ordinary'
             for file, ranges in spans.items() for start, end in ranges]
    rows = [(describe(key), row[0], row[-1]) for key, row in bodies.items() if key[1] == b'root'.hex()]
    assert rows == [(key, 'checked', EMPTY_EDITS) for key in sorted(roots)], rows
    visits = [row[:3] for row in events.values() if row[0].startswith('lane 0 root:')]
    assert visits == [
        *([key, 'types_published', 'published'] for key in roots),
        *([key, 'resolve', 'walked'] for key in roots)], visits


def missing_import_lanes(data, *, apply):
    lanes, bodies, events, cache = read_all(data)
    assert list(lanes) == ([0, 1, 2] if apply else [0, 1]) and not cache, (lanes, cache)
    before = '5ac82d1eeb4f5af9d9a5a6214d42b1cb'
    after = 'fe7410e2b8b5f977d3f0079f3381e5e1'
    for lane, fields in lanes.items():
        # The enum's missing std stops the fast pass before any body. The
        # diagnostic retry still checks both calls on the original text.
        counts = '3 0 3 0 0 0 0 0' if lane == 0 else '5 4 1 0 0 0 9 0'
        assert fields == [target_cases.host_target(), 'errors' if lane == 1 else 'fast', 'false', 'all',
                          str(apply).lower(), after if lane == 2 else before, *counts.split()], fields
        prefix = f'lane {lane} '
        shop, orders, prices = (153, 99, 105) if lane == 2 else (141, 79, 93)
        half = prefix + f'root:src/shop.kova[{shop},{shop + 40}) function ordinary'
        total = prefix + f'root:src/orders/orders.kova[{orders},{orders + 68}) function ordinary'
        price = prefix + f'root:src/prices/prices.kova[{prices},{prices + 63}) function ordinary'
        rows = [(describe(k), row) for k, row in bodies.items() if k[0] == lane]
        if lane == 0:
            assert rows == [(key, ['deferred'] + ['-'] * 6) for key in (total, price, half)], rows
            continue
        maximum = prefix + 'std:math/math.kova[1289,1468) function '
        instance = maximum + "concrete '1:B3:i64'"
        template = maximum + 'template'
        # One missing-import piece each: insert "import shop::prices\n"
        # at byte 12 of orders, and "import shop\n" at byte 88 of prices.
        edits = ['cbc37b41a61191d41c6406259de3a6a8', '2f32062a21e9d8e8381b191687e1580d']
        if lane == 2:
            edits = [EMPTY_EDITS, EMPTY_EDITS]
        assert [(key, row[0], row[-1]) for key, row in rows] == [
            (total, 'checked', edits[0]), (price, 'checked', edits[1]), (half, 'checked', EMPTY_EDITS),
            (instance, 'validated', '-'), (template, 'checked', EMPTY_EDITS)], rows
        for _, row in rows[:3]:
            assert [field != '-' for field in row[1:-1]] == [True, True, False, True, False]
        assert rows[3][1][1:] == ['-'] * 6 and '-' not in rows[4][1]
        visits = [row[:3] for (number, _), row in events.items() if number == lane]
        assert visits == [
            *([key, 'types_published', 'published'] for key in (half, total, price)),
            [half, 'resolve', 'walked'], [total, 'resolve', 'walked'],
            [template, 'publish', 'published'], [instance, 'discover', 'discovered'],
            [price, 'resolve', 'walked'], [instance, 'resolve', 'walked']], visits


def unused_import_lanes(data):
    lanes, bodies, events, cache = read_all(data)
    assert list(lanes) == [0, 1, 2] and not cache, (lanes, cache)
    # Length-prefixed root, relative path and text in source order. The first
    # pass leaves `import std` in two files; the second removes it too.
    snapshots = [('d8c4bab2de4b54c62bf841f249638216', (22, 61, 33)),
                 ('95fb7e4ef8ce838657c57bfc61896402', (4, 46, 16)),
                 ('de97298239b9a96772022f151a22b8e6', (4, 34, 4))]
    for lane, (snapshot, starts) in enumerate(snapshots):
        assert lanes[lane] == [target_cases.host_target(), 'fast', 'false', 'all', 'true', snapshot,
                               '6', '5', '1', '0', '0', '0', '11', '0'], lanes[lane]
        prefix = f'lane {lane} '
        roots = [prefix + 'root:src/shop.kova[22,83) function ordinary']
        for suffix, start, size in zip(('', '_std', '_two'), starts, (29, 29, 31)):
            roots.append(prefix + f'root:src/spare/spare{suffix}.kova[{start},{start + size}) function ordinary')
        maximum = prefix + 'std:math/math.kova[1289,1468) function '
        instance = maximum + "concrete '1:B3:i64'"
        template = maximum + 'template'
        rows = [(describe(key), row[0], row[-1]) for key, row in bodies.items() if key[0] == lane]
        assert rows == [(key, 'checked', EMPTY_EDITS) for key in roots] + [
            (instance, 'validated', '-'), (template, 'checked', EMPTY_EDITS)], rows
        visits = [row[:3] for (number, _), row in events.items() if number == lane]
        assert visits == [
            *([key, 'types_published', 'published'] for key in roots),
            [template, 'publish', 'published'], [instance, 'discover', 'discovered'],
            *([key, 'resolve', 'walked'] for key in [roots[0], instance, *roots[1:]]),
        ], visits


def test_call_identity(data):
    lanes, bodies, events, cache = read_all(data)
    assert list(lanes) == list(range(6)) and not cache, (lanes, cache)
    # test --fixes emits the original, then checks each of five independent edits.
    # biggest calls math::max<i64>: the type marker moves from the call's
    # type-argument list to its target. The resolution walk is the same.
    snapshots = ['d8c4bab2de4b54c62bf841f249638216', '0a1dbba81b2c8998b4c879e21f4b2d66',
                 'e5e5bf5846d41316a819139c59a8c3d5', '3dfc285daa5dc5be976fea5c72ecf527',
                 '40310c91ee9594296454e6adb54e9f58', '74c169a9ed307f024f1b0171f84557b3']
    for lane, snapshot in enumerate(snapshots):
        emitted = lane == 0
        assert lanes[lane][:6] == [target_cases.host_target(), 'fast', str(emitted).lower(), 'root', 'true', snapshot]
        assert lanes[lane][6:] == ['6', '5', '1', '0', '0', '0', '15' if emitted else '11', '0']
        prefix = f'lane {lane} '
        caller = prefix + 'root:src/shop.kova[22,83) function ordinary'
        maximum = prefix + 'std:math/math.kova[1289,1468) function '
        instance = maximum + "concrete '1:B3:i64'"
        rows = {describe(key): row for key, row in bodies.items() if key[0] == lane}
        assert rows[caller] == [
            'specialized' if emitted else 'checked',
            '6218ccc332e908fbb583e56d1e42cf3c' if emitted else 'b2977393d655ea6a49bba55f113eac0e',
            '2a9fec282f27ce1135c4b1ad79c64ad7' if emitted else 'bd799f3b07953c6f37f29eb7595e1852',
            '147fd54aa611fc6a8c11884d008c1527' if emitted else '-',
            'd87f3af62f023304e11bc8001da81a48',
            'dcb57ba67fe5550f4c3e45d2b33074ba' if emitted else '-',
            'af1349b9f5f9a1a6a0404dea36dcc949'], rows[caller]
        assert rows[instance] == ['validated'] + ['-'] * 6
        visits = [row for (number, _), row in events.items() if number == lane]
        assert visits[4:9 if emitted else 8] == [
            [maximum + 'template', 'publish', 'published', '-'],
            [instance, 'discover', 'discovered', '-'],
            [caller, 'resolve', 'walked', 'd1bde6a79add7e918c3019f5d154bec7'],
            *([[caller, 'publish', 'published', '-']] if emitted else []),
            [instance, 'resolve', 'walked', 'b0e826a5da506a26ed128a87d49a6471']], visits


def apply_receipts(kova, work, env):
    def files(directory):
        return {p.relative_to(directory).as_posix(): p.read_bytes() for p in directory.rglob('*') if p.is_file()}

    def observe(name, fixture, command, flags, answer, expected):
        dump = work / f'{name}.tsv'
        for mode in ('plain', 'observed'):
            source = shutil.copytree(fixture, work / f'{name}-{mode}')
            cache = work / f'{source.name}-cache'
            options = dict(env, XDG_CACHE_HOME=str(cache), KOVA_CACHE='1')
            options.pop('KOVA_INTERNAL_CHECKED_BODIES', None)
            if command == 'check':
                options['KOVA_INTERNAL_CACHE_STATS'] = '1'
            if mode == 'observed':
                options['KOVA_INTERNAL_CHECKED_BODIES'] = str(dump)
            result = subprocess.run([kova, command, '--release', *flags, '.'],
                                    cwd=source, env=options, capture_output=True, timeout=30)
            assert (result.returncode, result.stdout, result.stderr) == answer, result
            assert files(source) == expected and not files(cache), (name, mode)
        return dump.read_bytes()

    fixture = ROOT / 'tests/cases/modules/err_import_apply_unused'
    original = files(fixture)
    report = original['expected.txt'].split(b'exit: 1\n')[0]
    test_call_identity(observe('test-calls', fixture, 'test', ['--fixes'], (1, report, b''), original))

    for case, edits in [
        ('err_import_apply', {
            'src/shop.kova': (b'pub enum', b'import std\n\npub enum'),
            'src/orders/orders.kova': (b'import shop\n', b'import shop\nimport shop::prices\n'),
            'src/prices/prices.kova': (b'import std::math\n', b'import std::math\nimport shop\n'),
        }),
        ('err_import_apply_unused', {
            'src/spare/spare.kova': (b'import std::math\n\n', b''),
            'src/spare/spare_std.kova': (b'import std::fs\nimport std\n\n', b''),
            'src/spare/spare_two.kova': (b'import std::math\nimport std\n\n', b''),
        }),
    ]:
        fixture = ROOT / 'tests/cases/modules' / case
        expected = files(fixture)
        for path, (before, after) in edits.items():
            expected[path] = expected[path].replace(before, after, 1)
        action = expected['tests.txt'].splitlines()[0]
        command, *flags = action.decode().split()
        stats = b'check summaries: probes 0 skipped 0 verified 0 written 0\n'
        report = expected['expected.txt'].split(b'test: ' + action + b'\n')[1].split(b'exit: 0\n')[0]
        data = observe(case, fixture, command, flags, (0, report, stats), expected)
        if case == 'err_import_apply_unused':
            unused_import_lanes(data)
        else:
            missing_import_lanes(data, apply=True)


def body_cache_probes(kova, work, env):
    work.mkdir()
    source = work / 'probe.kova'
    # A restored local can name an array type still unread in the installed prefix.
    program = b'''fn main() {
    var xs: [2]u32 = [1, 2]
    xs[1] = 5
    xs[0] += xs[1]
    if xs[0] != 6 {
        panic("bad sum")
    }
}
'''
    options = dict(env, KOVA_CACHE='1', KOVA_CACHE_VERIFY='0', KOVA_INTERNAL_CACHE_STATS='1')
    options.pop('KOVA_INTERNAL_CHECKED_BODIES', None)

    def invoke(command, mode, state):
        source.write_bytes(program)
        settings = dict(options, XDG_CACHE_HOME=str(work / f'{command}-{mode}'))
        dump = work / f'{command}-{state}.tsv'
        if mode == 'on':
            settings['KOVA_INTERNAL_CHECKED_BODIES'] = str(dump)
        args = [kova, command]
        if command == 'build':
            args.append('--out-dir=out')
        result = subprocess.run([*args, source.name], cwd=work, env=settings, capture_output=True, timeout=30)
        hits = int(state == 'warm')
        stats = f'check summaries: probes 1 skipped {hits} verified 0 written {1 - hits}\n'
        if command == 'build':
            stats += f'native fragments: probes 1 early {hits} verified 0 written {1 - hits}\n'
        assert result.returncode == 0 and result.stderr == stats.encode(), result
        assert dump.exists() == (mode == 'on'), dump
        product = None
        if command == 'build':
            product = (work / 'out/probe').read_bytes()
            shutil.rmtree(work / 'out')
        return result.stdout, result.stderr, source.read_bytes(), product

    key = 'lane 0 root:probe.kova[0,125) function ordinary'
    for command in ('build', 'check'):
        for state in ('cold', 'warm'):
            plain = invoke(command, 'off', state)
            observed = invoke(command, 'on', state)
            assert plain == observed, (command, state)
            receipt = (work / f'{command}-{state}.tsv').read_bytes()
            if command == 'check' and state == 'warm':
                # A diagnostic hit has no tree or resolution digest. Don't invent a walk.
                assert receipt == b'receipt unported: zig:checker/check_cache.zig:Cache.lookup\n'
                continue
            lanes, bodies, events, cache = read_all(receipt)
            assert [describe(k) for k in bodies] == [key], bodies
            row, = bodies.values()
            expected = [['-', 'world', 'store']]
            if state == 'cold':
                expected += [[key, 'lookup', 'miss'], [key, 'contain:check', 'inside']]
                if command == 'build':
                    assert row[0] == 'specialized' and '-' not in row, row
                    cold = row[1:]
                    digest = events[0, 1][-1]
                    snapshot = lanes[0][5]
                else:
                    # Check omits sealed facts and their occurrences, not the tree or edits.
                    assert row[0] == 'checked' and row[1] != '-', row
                    assert row[2:] == [cold[1], '-', cold[3], '-', cold[5]], row
                visits = [[key, 'types_published', 'published', '-'], [key, 'resolve', 'walked', digest]]
                if command == 'build':
                    visits.append([key, 'publish', 'published', '-'])
            else:
                expected.append([key, 'lookup', 'hit'])
                assert row == ['replayed', *cold], row
                visits = [[key, 'resolve', 'cached', digest], [key, 'replay', 'reconstructed', '-']]
            assert lanes[0][5] == snapshot, lanes
            assert list(lanes) == [0] and lanes[0][-8:] == ['1', '1', '0', '0', '0', '0', str(len(visits)), '0'], lanes
            assert list(events.values()) == visits, events
            assert list(cache.values()) == expected, cache


def checked_bodies(kova, work, env):
    source = work / 'receipt.kova'
    source.write_text('''fn answer() u32 {
    return 1
}

fn main() {
    if answer() == 2 {
        panic("wrong answer")
    }
}
''')
    dump = work / 'bodies.tsv'
    env = dict(env, KOVA_INTERNAL_CHECKED_BODIES=str(dump), KOVA_CACHE='1',
               KOVA_CACHE_VERIFY='0', XDG_CACHE_HOME=str(work / 'body-cache'))

    def invoke(command):
        subprocess.run([kova, command, source.name], cwd=work, env=env, check=True, timeout=30)
        return dump.read_bytes()

    # A written build primes the summaries; the hosted image needs different fragments.
    cold = invoke('build')
    warm = invoke('run')
    _, cold_rows, cold_events = read(cold)
    _, warm_rows, warm_events = read(warm)
    assert cold_rows.keys() == warm_rows.keys() and len(warm_rows) == 2
    for key, row in warm_rows.items():
        assert row[0] == 'replayed' and row[1:] == cold_rows[key][1:], (key, row, cold_rows[key])
    assert differences(cold, cold) == []
    assert any(': status:' in row for row in differences(cold, warm))
    assert any(row[1:3] == ['publish', 'published'] for row in cold_events.values())
    assert {row[1] for row in warm_events.values()} == {'resolve', 'replay'}
    assert {row[2] for row in warm_events.values()} == {'cached', 'reconstructed'}

    # The diagnostic retry must not adopt the fact-exporting build path.
    broken = shutil.copytree(ROOT / 'tests/cases/c-abi/err_type_too_big_c', work / 'broken')
    command = [kova, 'check', str(broken)]
    plain = dict(env)
    del plain['KOVA_INTERNAL_CHECKED_BODIES']
    no_destination = dict(env, KOVA_INTERNAL_CHECKED_BODIES=str(work / 'missing' / dump.name))
    a, b, c = (subprocess.run(command, cwd=work, env=e, capture_output=True, timeout=30)
               for e in (plain, env, no_destination))
    assert a.returncode == b.returncode == c.returncode != 0
    assert (a.stdout, a.stderr) == (b.stdout, b.stderr) == (c.stdout, c.stderr)
    # The result dump can recover pending edits in a private check. That
    # check must not add an attempt to the checked-body receipt.
    before = dump.read_bytes()
    both = dict(env, KOVA_INTERNAL_RESULT_HASHES=str(work / 'error-results.tsv'))
    paired = subprocess.run(command, cwd=work, env=both, capture_output=True, timeout=30)
    assert (b.returncode, b.stdout, b.stderr) == (paired.returncode, paired.stdout, paired.stderr), paired
    assert dump.read_bytes() == before

    # An inherited witness calls a specialized method. Observing it must not
    # affect either the executable or which summaries/fragments are used.
    witness = work / 'witness.kova'
    witness.write_text('''interface Measure {
    fn (m: Self).read() u32
}

interface Child extends Measure {}

struct Meter<T> implements Child {
    tag: T,
    value: u32,
}

fn first(value: u32) u32 {
    return value + 1
}

fn other(value: u32) u32 {
    return value + 2
}

fn (m: Meter<T>).read() u32 {
    return first(m.value)
}

fn read_child(m: Child) u32 {
    return m.read()
}

fn main() {
    if read_child(Meter<u8>{ tag: 0, value: 42 }) != 43 {
        panic("wrong witness")
    }
}
''')
    command = [kova, 'build', '--out-dir=.', witness.name]
    executable = witness.with_suffix('')

    def builds(e, cache):
        e = dict(e, XDG_CACHE_HOME=str(work / cache), KOVA_INTERNAL_CACHE_STATS='1')
        for warm in (False, True):
            dump.unlink(missing_ok=True)
            result = subprocess.run(command, cwd=work, env=e, capture_output=True, timeout=30)
            assert result.returncode == 0, result
            hits = re.search(rb'fragment cache: .* hits=(\d+)', result.stderr)
            assert hits and (int(hits[1]) > 0) == warm, result
            if 'KOVA_INTERNAL_CHECKED_BODIES' in e:
                _, rows, _ = read(dump.read_bytes())
                if not warm:
                    assert any(key[-1].startswith('concrete') and row[0] == 'specialized'
                               for key, row in rows.items())
            else:
                assert not dump.exists()
            yield result.stdout, result.stderr, executable.read_bytes()
            executable.unlink()

    cold_warm = list(builds(plain, 'witness-off'))
    assert cold_warm == list(builds(env, 'witness-on'))

    # Validation of a concrete method resolves targets without publishing its tree.
    command = [kova, 'check', witness.name]
    checked = [subprocess.run(command, cwd=work, env=dict(e, KOVA_CACHE='0'), capture_output=True, timeout=30)
               for e in (plain, env)]
    assert checked[0].returncode == checked[1].returncode == 0, checked
    assert (checked[0].stdout, checked[0].stderr) == (checked[1].stdout, checked[1].stderr)
    validation = dump.read_bytes()
    lanes, rows, events = read(validation)
    assert any(key[-1].startswith('concrete') and row[:2] == ['validated', '-'] for key, row in rows.items())
    assert all(lane[-3] == lane[-1] == '0' for lane in lanes.values())
    assert any(row[1] == 'discover' for row in events.values())
    assert not any(row[1] == 'publish' and ' concrete ' in row[0] for row in events.values())

    # Strip an observation but retain its admission: the remaining receipt is valid.
    def omit_event(receipt, kind, role):
        lines = [line.split(b'\t') for line in receipt.splitlines()]
        i = next(i for i, row in enumerate(lines)
                 if row[0] == b'event' and row[-3] == kind and row[7].startswith(role))
        lane, seq = lines.pop(i)[1:3]
        for row in lines:
            if row[0] == b'lane' and row[1] == lane:
                row[-1] = str(int(row[-1]) + 1).encode()
            elif row[0] == b'event' and row[1] == lane and int(row[2]) > int(seq):
                row[2] = str(int(row[2]) - 1).encode()
        return b'\n'.join(b'\t'.join(row) for row in lines) + b'\n'

    assert any('missing events' in row for row in differences(validation, omit_event(validation, b'discover', b'function')))
    # The two targets have the same signature and replacing the name leaves
    # every body span fixed. The concrete instance still has no tree to hash.
    witness.write_text(witness.read_text().replace('first(m.value)', 'other(m.value)'))
    subprocess.run(command, cwd=work, env=dict(env, KOVA_CACHE='0'), capture_output=True, check=True, timeout=30)
    changed = dump.read_bytes()
    _, changed_rows, _ = read(changed)
    concrete = {key: row for key, row in rows.items() if row[0] == 'validated'}
    assert concrete and all(changed_rows[key] == row for key, row in concrete.items())
    diff = differences(validation, changed)
    assert any(' concrete ' in row and '(resolve): resolution:' in row for row in diff), diff

    closures = shutil.copytree(ROOT / 'tests/cases/generics/anonymous', work / 'closures')
    subprocess.run([kova, 'check', closures], cwd=work, env=env, check=True, timeout=30)
    nested = dump.read_bytes()
    lanes, rows, _ = read(nested)
    assert any(key[-2].startswith('closure/closure') and row[1] != '-' for key, row in rows.items())
    assert all(lane[-3] == lane[-1] == '0' for lane in lanes.values())
    assert any('missing events' in row for row in differences(nested, omit_event(nested, b'publish', b'closure/closure')))

    # A foreign function pointer's formal has an ABI shape but no declaration site.
    callback = shutil.copytree(ROOT / 'tests/cases/c-abi/c_function_pointer_calls', work / 'callback')
    subprocess.run([kova, 'check', callback], cwd=work, env=env, check=True, timeout=30)
    _, callback_rows, _ = read(dump.read_bytes())
    assert any(row[0] == 'checked' for row in callback_rows.values())

    # Deriving wire bodies can grow the function table during specialization.
    wire = shutil.copytree(ROOT / 'tests/cases/encoding/serde_json', work / 'wire')
    subprocess.run([kova, 'build', wire], cwd=work, env=env, check=True, timeout=30)
    read(dump.read_bytes())


def core_graph_receipts(kova, work, env):
    work.mkdir()
    source = work / 'splice.kova'
    original = """fn first(a: u32, b: u32) u32 {
    return a ^ b
}

fn second(a: u32, b: u32) u32 {
    return a | b
}

fn main() {
    if first(1, 2) == 32 || second(3, 4) == 32 {
        panic("unexpected result")
    }
}
"""
    env = dict(env, SOURCE_DATE_EPOCH='946684800')
    command = [kova, 'build', '--release', '--no-cache', '--out-dir=out', source.name]

    def build(label=None, text=original, opt='simplify.fold,inline,promote'):
        source.write_text(text)
        settings = dict(env, KOVA_INTERNAL_OPT=opt)
        path = work / f'{label}.tsv'
        if label:
            settings['KOVA_INTERNAL_CORE_GRAPHS'] = str(path)
            settings['KOVA_INTERNAL_CORE_GRAPH_ROWS'] = str(path.with_suffix('.cgi'))
        result = subprocess.run(command, cwd=work, env=settings, capture_output=True, timeout=30)
        assert result.returncode == 0, result.stderr
        return (path.read_bytes() if label else None,
                (result.returncode, result.stdout, result.stderr, (work / 'out/splice').read_bytes()))

    base, output = build('base')
    same, again = build('same')
    assert output == again == build()[1], 'recording changed the command result'
    assert core_graphs.differences(base, same) == []
    raw = (work / 'base.cgi').read_bytes()
    assert core_graphs.row_differences(base, raw, (work / 'same.cgi').read_bytes()) == []
    try:
        core_graphs.row_differences(base, raw, raw[:-1])
    except ValueError as err:
        assert 'incomplete CGI3' in str(err), err
    else:
        raise AssertionError('truncated CGI3 receipt accepted')

    for label, changed in (('opcode', original.replace('a ^ b', 'a & b')),
                           ('operand order', original.replace('a ^ b', 'b ^ a'))):
        receipt, _ = build(label, changed)
        diff = core_graphs.differences(base, receipt)
        assert any('splice.kova[0,' in d and 'stage pre-opt: ops:' in d for d in diff), diff

    receipt, _ = build('constant-bits', original.replace('first(1, 2)', 'first(7, 2)'))
    diff = core_graphs.differences(base, receipt)
    assert any('stage pre-opt: constants:' in d for d in diff), diff

    receipt, _ = build('no-fold', opt='simplify.dead,inline,promote')
    diff = core_graphs.differences(base, receipt)
    assert not any('stage pre-opt:' in d for d in diff), diff
    assert any('stage simplify-after-promote: ops:' in d for d in diff), diff

    # Same admissions, in the wrong order; the graph rows still match.
    rows = base.decode('ascii').splitlines()
    x, y, *_ = [i for i, row in enumerate(rows) if row.startswith('inline-admission\t') and '"admitted"' in row]
    a, b = rows[x].split('\t', 3), rows[y].split('\t', 3)
    a[-1], b[-1] = b[-1], a[-1]
    rows[x], rows[y] = '\t'.join(a), '\t'.join(b)
    diff = core_graphs.differences(base, ('\n'.join(rows) + '\n').encode('ascii'))
    assert len(diff) == 1 and 'tape' in diff[0] and 'inline-admission' in diff[0], diff

    # Swap the two returned operands. After simplify removes the return
    # copies, the operations agree but the blocks return different values.
    branch = """fn choice(a: bool, b: u32, c: u32) u32 {
    if a {
        return %s
    }
    return %s
}

fn main() {
    if choice(false, 3, 4) == 0 {
        panic("unexpected result")
    }
}
"""
    left, _ = build('return-left', branch % ('b', 'c'), opt='simplify')
    right, _ = build('return-right', branch % ('c', 'b'), opt='simplify')
    diff = core_graphs.differences(left, right)
    assert any('splice.kova[0,' in d and 'stage simplify: blocks:' in d for d in diff), diff

    # Compare equivalent cold and warm caches, including their admission stats.
    cached = dict(env, KOVA_CACHE='1', KOVA_CACHE_VERIFY='0', KOVA_INTERNAL_CACHE_STATS='1')
    source.write_text(original)
    build_dev = [kova, 'build', '--out-dir=out', source.name]
    results = {}
    cold_graphs = None
    for observer in ('off', 'on'):
        settings = dict(cached, XDG_CACHE_HOME=str(work / f'cache-{observer}'))
        for state, hits in (('cold', 0), ('warm', 3)):
            dump = work / f'{state}.tsv'
            if observer == 'on':
                settings['KOVA_INTERNAL_CORE_GRAPHS'] = str(dump)
            result = subprocess.run(build_dev, cwd=work, env=settings, capture_output=True, timeout=30)
            assert result.returncode == 0 and f'fragments {hits} hit {3 - hits} written'.encode() in result.stderr, result
            observed = (result.stdout, result.stderr, (work / 'out/splice').read_bytes())
            if observer == 'off':
                results[state] = observed
            else:
                assert results[state] == observed, f'recording changed the {state} build'
                _, graphs, tape, _ = core_graphs.read(dump.read_bytes())[0]
                assert sum(row[0] == 'fragment-hit' for row in tape) == hits, tape
                # The written startup wrapper is not cached. Only it should
                # still lower; the three source bodies must stay cached.
                if state == 'cold':
                    cold_graphs = {key: row for key, row in graphs.items() if key[0] == '-'}
                    assert cold_graphs and len(cold_graphs) < len(graphs), graphs
                else:
                    assert graphs == cold_graphs, 'warm fragment hits must not force source lowering'


def graph_cache_probes(kova, work, env):
    """Candidate stats and graph tape must report the same actual replay decisions."""
    work.mkdir()
    source = work / 'graph.kova'
    source.write_text('''fn double(n: u32) u32 {
    return n + n
}

fn main() {
    if double(3) != 6 {
        panic("bad sum")
    }
}
''')
    def compare_recordings(label):
        receipt = (work / f'on-{label}.tsv').read_bytes()
        raw = (work / f'on-{label}.cgi').read_bytes()
        assert receipt == (work / f'repeat-{label}.tsv').read_bytes()
        assert core_graphs.row_differences(receipt, raw, (work / f'repeat-{label}.cgi').read_bytes()) == []
        return core_graphs.read(receipt)

    results = {}
    for mode in ('off', 'on', 'repeat'):
        settings = dict(env, SOURCE_DATE_EPOCH='946684800', XDG_CACHE_HOME=str(work / mode),
                        KOVA_CACHE='1', KOVA_CACHE_VERIFY='0', KOVA_INTERNAL_CACHE_STATS='1')
        for state, hits in (('cold', 0), ('warm', 2)):
            if mode != 'off':
                tsv, rows = work / f'{mode}-{state}.tsv', work / f'{mode}-{state}.cgi'
                settings.update(KOVA_INTERNAL_CORE_GRAPHS=str(tsv), KOVA_INTERNAL_CORE_GRAPH_ROWS=str(rows))
            result = subprocess.run([kova, 'build', '--out-dir=out', source.name], cwd=work,
                                    env=settings, capture_output=True, timeout=30)
            stats = (f'check summaries: probes 2 skipped {hits} verified 0 written {2 - hits}\n'
                     f'native fragments: probes 2 early {hits} verified 0 written {2 - hits}\n')
            assert result.returncode == 0 and result.stderr == stats.encode(), result
            observed = result.stdout, result.stderr, source.read_bytes(), (work / 'out/graph').read_bytes()
            shutil.rmtree(work / 'out')
            if mode == 'off':
                results[state] = observed
                continue
            assert observed == results[state], state
            if mode != 'repeat':
                continue
            (_, graphs, tape, _), = compare_recordings(state)
            assert sum(row[0] == 'fragment-hit' for row in tape) == hits, tape
            entries = {name: digest for kind, name, digest in tape if kind == 'entry'}
            if state == 'cold':
                cold_entries = entries
                assert sum(k[0] != '-' and k[-1] == 'pre-opt' for k in graphs) == 2, graphs
                startup = {k: v for k, v in graphs.items() if k[0] == '-'}
                assert startup, graphs
            else:
                assert graphs == startup, graphs
                assert len(entries) == 2 and entries.keys() == cold_entries.keys()
                assert all(entries[k] != cold_entries[k] for k in entries), entries

    # Release demand suspends the caller, transports the receiver and
    # instantiates the generic. Only the surviving body reaches emission.
    source.write_text('''struct Pair {
    x: u32,
    y: u32,
}

fn identity<T>(value: own T) T {
    return value
}

fn (p: Pair).sum() u32 {
    return p.x + p.y
}

fn main() {
    if identity(Pair{ x: 3, y: 4 }.sum()) != 7 {
        panic("bad sum")
    }
}
''')
    settings = dict(env, SOURCE_DATE_EPOCH='946684800')
    for mode in ('off', 'on', 'repeat', 'collision'):
        if mode in ('on', 'repeat'):
            tsv, rows = work / f'{mode}-release.tsv', work / f'{mode}-release.cgi'
            settings.update(KOVA_INTERNAL_CORE_GRAPHS=str(tsv), KOVA_INTERNAL_CORE_GRAPH_ROWS=str(rows))
        elif mode == 'collision':
            settings.update(KOVA_INTERNAL_CORE_GRAPHS=str(source), KOVA_INTERNAL_CORE_GRAPH_ROWS=str(work / 'unused'))
        result = subprocess.run([kova, 'build', '--release', '--no-cache', '--out-dir=out', source.name],
                                cwd=work, env=settings, capture_output=True, timeout=30)
        assert result.returncode == 0, result
        observed = result.stdout, result.stderr, source.read_bytes(), (work / 'out/graph').read_bytes()
        shutil.rmtree(work / 'out')
        if mode == 'off':
            baseline = observed
        else:
            assert observed == baseline, 'recording changed the release build'
    assert not (work / 'unused').exists(), 'published rows without the corresponding tape'
    (_, graphs, tape, _), = compare_recordings('release')
    assert any(k[5].startswith('concrete') and k[-1] == 'pre-opt' for k in graphs), graphs
    for stage, status in [('translated', 'unchecked'), ('transport', 'verified')]:
        assert [v[-1] for k, v in graphs.items() if k[-1] == stage] == [status, status], graphs
    assert sum(k[-1] == 'inline' and v[-1] == 'edited' for k, v in graphs.items()) == 1, graphs
    assert [kind for kind, _, _ in tape if kind.startswith('held-')] == [
        'held-emitted', 'held-dropped', 'held-dropped'], tape
    assert sum(kind == 'inline-admission' and '"admitted"' in row for kind, _, row in tape) == 2, tape


def main(kova, work, recorder):
    # Only these internal receipts still need the reference compiler.
    recordings = ((checked_bodies, work), (dump_cache_controls, work), (dump_test_cache, work),
                  (recorder_environment, work / 'recorder-env'), (core_graph_receipts, work / 'core-graphs'))
    names = ', '.join(check.__name__ for check, _ in recordings)
    roles = f'CLI smoke: candidate={kova} recorder={recorder} ({names})'
    print(roles, flush=True)
    no_core_dumps()
    work.mkdir()
    os.environ['TMPDIR'] = str(work)
    env = dict(os.environ, XDG_CACHE_HOME=str(work / 'cache'), KOVA_TEST_FRESH='1')
    subprocess.run([sys.executable, '-B', ROOT / 'tools/difftest.py', kova,
                    '--seeds=0..0', '--output', work / 'difftest'], check=True, env=env, timeout=60)
    tested = scoped_failure(kova, work)
    test_selection(kova, work, env)
    measurement_layout(kova, work, env)
    first_written_type(kova, work, env)
    if 'KOVA_SELFHOST_STD_SNAPSHOT' in env:
        standalone_install(kova, work / 'standalone', env)
    packed_replay(kova, work / 'packed', env)
    generated_replay(kova, work / 'generated', env)
    assert build_output_flags(kova) == ('--out-dir=.',), 'build output flag missing from CLI help'
    benchmark('lox', kova, work / 'bench', verify_lowered=False)
    subprocess.run(['bash', ROOT / 'tests/probes/checked-heap/probe.sh', kova, '', '', '--smoke'],
                   check=True, env=env, timeout=30)
    block = check_docs.CodeBlock('cli smoke', 1, 1, 'fn broken(\n', 'syntax')
    failure = check_docs.check_block(kova, block, work / 'docs', env)
    assert failure is None, failure
    assert check_docs.runs_here(kova), f'this machine\'s target missing from `kova build --help`: {built_targets(kova)}'
    soundness(kova, work, env, tested)
    acceptance(kova, work)
    c_summary_history(kova, work / 'c-summary', env)
    shared_header(kova, work / 'shared-header', env)
    replay_diagnostics(kova, work / 'replay-diagnostics', env)
    candidate_receipts(kova, work / 'precheck', env)
    apply_receipts(kova, work, env)
    body_cache_probes(kova, work / 'body-cache-probes', env)
    graph_cache_probes(kova, work / 'graph-cache-probes', env)
    written_test_environment(kova, work / 'written-env', env)
    for check, directory in recordings:
        check(recorder, directory, env)
    print(f'{roles} passed', flush=True)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova', type=Path)
    parser.add_argument('work', type=Path)
    parser.add_argument('--recorder', type=Path, help='reference compiler for internal receipts')
    args = parser.parse_args()
    main(args.kova.resolve(), args.work.resolve(), (args.recorder or args.kova).resolve())
