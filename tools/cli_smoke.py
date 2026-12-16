#!/usr/bin/env python3
"""One live item per CLI-output consumer, using the same entry points as the lanes."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

import check_docs
from checked_bodies import differences, read
import core_check
from kova_output import build_output_flags, built_targets, replay_commands, test_report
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


def core(kova, work):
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
    flags = ['--name=fails']
    tested = core_check.run_kova([kova, 'test', *flags, source], cwd=work, env=check.env,
                                 capture_output=True, timeout=30)
    assert tested.returncode == 1 and not tested.stderr and len(replay_commands(tested.stdout)) == 1, tested
    # The real development trace belongs to the failure body, before replay, not to the verdict.
    report = test_report(tested.stdout)
    assert report and len(report[1]) == 1, tested
    row, = report[1]
    assert '      error trace:' in row.details and any(' in middle (try)' in line for line in row.details), tested
    check.test_agreement(source, work / 'oracle', tested, flags)
    return tested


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
        suite.action(source, 'test', tests=tests)
        assert suite.verdicts == ['pass'], suite.verdicts
    else:
        tested = core_check.run_kova([kova, 'test', source], cwd=work, capture_output=True, timeout=30)
        native_accept.test_labels(tested.returncode, tested.stdout, tested.stderr, tests)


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
    _, cold_rows = read(cold)
    _, warm_rows = read(warm)
    assert cold_rows.keys() == warm_rows.keys() and len(warm_rows) == 2
    for key, row in warm_rows.items():
        assert row[0] == 'replayed' and row[1:] == cold_rows[key][1:], (key, row, cold_rows[key])
    assert differences(cold, cold) == []
    assert all(': status:' in row for row in differences(cold, warm))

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

fn (m: Meter<T>).read() u32 {
    return m.value
}

fn read_child(m: Child) u32 {
    return m.read()
}

fn main() {
    if read_child(Meter<u8>{ tag: 0, value: 42 }) != 42 {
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
                _, rows = read(dump.read_bytes())
                if not warm:
                    assert any(key[-1].startswith('concrete') and row[0] == 'specialized'
                               for key, row in rows.items())
            else:
                assert not dump.exists()
            yield result.stdout, result.stderr, executable.read_bytes()
            executable.unlink()

    cold_warm = list(builds(plain, 'witness-off'))
    assert cold_warm == list(builds(env, 'witness-on'))

    # A foreign function pointer's formal has an ABI shape but no declaration site.
    callback = shutil.copytree(ROOT / 'tests/cases/c-abi/c_function_pointer_calls', work / 'callback')
    subprocess.run([kova, 'check', callback], cwd=work, env=env, check=True, timeout=30)
    _, callback_rows = read(dump.read_bytes())
    assert any(row[0] == 'checked' for row in callback_rows.values())

    # Deriving wire bodies can grow the function table during specialization.
    wire = shutil.copytree(ROOT / 'tests/cases/encoding/serde_json', work / 'wire')
    subprocess.run([kova, 'build', wire], cwd=work, env=env, check=True, timeout=30)
    read(dump.read_bytes())


def main(kova, work):
    no_core_dumps()
    work.mkdir()
    os.environ['TMPDIR'] = str(work)
    env = dict(os.environ, XDG_CACHE_HOME=str(work / 'cache'), KOVA_TEST_FRESH='1')
    subprocess.run([sys.executable, '-B', ROOT / 'tools/difftest.py', kova,
                    '--seeds=0..0', '--output', work / 'difftest'], check=True, env=env, timeout=60)
    tested = core(kova, work)
    assert build_output_flags(kova) == ('--out-dir=.',), 'build output flag missing from CLI help'
    benchmark('lox', kova, work / 'bench')
    subprocess.run(['bash', ROOT / 'tests/probes/checked-heap/probe.sh', kova, '', '', '--smoke'],
                   check=True, env=env, timeout=30)
    block = check_docs.CodeBlock('cli smoke', 1, 1, 'fn broken(\n', 'syntax')
    failure = check_docs.check_block(kova, block, work / 'docs', env)
    assert failure is None, failure
    assert check_docs.runs_here(kova), f'this machine\'s target missing from `kova build --help`: {built_targets(kova)}'
    soundness(kova, work, env, tested)
    acceptance(kova, work)
    checked_bodies(kova, work, env)
    print('CLI smoke: difftest, core, bench, checked heap, docs, soundness, acceptance and checked bodies passed', flush=True)


if __name__ == '__main__':
    main(*(Path(arg).resolve() for arg in sys.argv[1:]))
