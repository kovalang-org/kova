#!/usr/bin/env python3
"""Exercise the core image route with executable artifacts and no pass cache.

Add a check to a section whose routing paths include its fixture. Put whole-route
sweeps in the committed test tier, not in SMOKE.

Each native product is compared with an LLVM build of the same source, from another
compiler (`--llvm-oracle`) or from the tested one (`--own-llvm`). The latter checks only
what the two back ends do separately: instruction selection, register allocation and
encoding. Both share one checker, one Core lowering and one optimiser, so a fault there
gives two equal, wrong answers. Only results that no compiler supplied can show it: the
casebooks (core_casebook.py), the computed programs (core_computed.py, core_programs.py) and the results
that a section or a fixture itself states.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
from contextlib import nullcontext
from dataclasses import dataclass
from functools import cache
import hashlib
import importlib.util
import itertools
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time
import traceback
from typing import Callable

import core_casebook
import core_computed
import core_programs
from kova_output import comparable_test_output, diagnostic_codes, summary, test_counts, test_report, without_package_banner
from no_core_dumps import no_core_dumps
from source_layout import program_name, source_target


ROOT = Path(__file__).resolve().parents[1]
IR_NAME = '-core.ll'  # A relative filename must not become a Clang option.
LINK_MAP = 'link-names'


LOC = 'bench/loc/kova'
LOC_TABLE = ('Language\tFiles\tBlank\tComment\tCode\n'
             'Kova\t2\t0\t0\t1\n'
             'Zig\t1\t1\t1\t1\n'
             'Total\t3\t1\t1\t2\n')
# From the frozen scoreboard's text actions. Deep need not unpack the archive.
TEXT_WALKS = {'lines': 317232048, 'split': 317652054, 'words': 317232048}


def bench_output(name):
    """What the bench main `name` prints: its checksum, as the frozen oracle records it, or nothing from `set`,
    which checks its checksum inside the program."""
    if name == 'set':
        return b''
    actions = json.loads((ROOT / 'bench/frozen/oracle/manifest.json').read_bytes())['actions']
    return f'{actions[name + "-main"]["checksum"]}\n'.encode()


def text_score(stdout, variant):
    checksum = TEXT_WALKS[variant]
    if re.fullmatch(fr'{checksum} [0-9]+\n', stdout):
        return f'{checksum}\n'
    return None


def loc_fixture(work):
    tree = work / 'tree'
    tree.mkdir()
    (tree / 'a.kova').write_text('fn main() {}\n')
    (tree / 'empty.kova').touch()
    (tree / 'b.zig').write_text('// comment\n\nconst x = 1;\n')
    (tree / 'zig-out').mkdir()
    (tree / 'zig-out/generated.zig').write_text('const skipped = 1;\n')
    return tree


def launch(kova, directory, name):
    """Builds and runs `name` under the checking heap in a fresh copy: a case
    (`path` or `path#main`) or a benchmark; checks it against its snapshot, or
    the program's own assertions. Returns the verdict and the route report."""
    path, _, variant = name.partition('#')
    if name.startswith('bench/'):
        source = ROOT / path
        artifact = source.parent.name
    else:
        source = ROOT / 'tests/cases' / path
        artifact = source.name if variant == 'main' else None
    if artifact:
        artifact = fixture_program(source)
    work = directory / name.replace('/', '-')
    work.mkdir(parents=True)
    tier = 'dev' if artifact or source.name.startswith('dev_') else 'release'
    copy = work / source.name if not artifact else work / 'src-package' / source.name
    shutil.copytree(source, copy)
    routes = work / 'routes'
    routes.mkdir()
    env = dict(os.environ, KOVA_INTERNAL_BACKEND_REPORT=str(routes), XDG_CACHE_HOME=str(work / 'cache'))
    try:
        result = invoke([kova, 'build' if artifact else 'test',
                         *(['--out-dir=.'] if artifact else []), *(['--release'] if tier == 'release' else []),
                         '--internal-checked-heap', str(source_target(copy))],
                        cwd=work, env=env, capture_output=True, timeout=60)
        result.stdout, result.stderr = result.stdout.decode(), result.stderr.decode()
        reports = list(routes.glob('*.jsonl'))
        image = json.loads(reports[0].read_text()) if len(reports) == 1 else None
        if image is None or image['gaps'] or result.returncode:
            return dict(verdict='failed', image=image, status=result.returncode, stdout=result.stdout, stderr=result.stderr)
        if artifact:
            result = invoke([work / artifact], cwd=work, env=env, capture_output=True, timeout=120)
            result.stdout, result.stderr = result.stdout.decode(), result.stderr.decode()
            if name.endswith('#main'):
                snapshot = (source / 'expected.txt').read_text()
                want = snapshot.split('\nrun: --internal-checked-heap main\n', 1)[1].split('\n\n', 1)[0].rstrip() + '\n'
                got = ('stdout:\n' + ''.join(f'| {line}\n' for line in result.stdout.splitlines()) if result.stdout else '')
                verdict = 'pass' if not result.stderr and got + f'exit: {result.returncode}\n' == want else 'failed'
            else:
                verdict = 'pass' if (result.returncode, result.stdout, result.stderr) == (0, '', '') else 'failed'
        else:
            result.stderr = without_package_banner(result.stderr, copy, work)
            results = image['root_results'] or []
            verdict = 'pass' if results and all(r in ('pass', 'expected_panic') for r in results) else 'failed'
            snapshot = source / 'expected.txt'
            if snapshot.is_file():
                want = snapshot.read_text().split('\n\n', 1)[0].rstrip() + '\n'
                if result.stdout + f'exit: {result.returncode}\n' != want or result.stderr:
                    verdict = 'failed'
        return dict(verdict=verdict, image=image, status=result.returncode,
                    stdout=result.stdout.replace(str(work), '<work>'), stderr=result.stderr.replace(str(work), '<work>'))
    except subprocess.TimeoutExpired:
        return dict(verdict='timed_out', image=None)


def invoke(argv, *, llvm=False, **kwargs):
    pair = argv[0]
    if isinstance(pair, Compilers):
        commands = ('--internal-llvm', '--internal-llvm-tests') if llvm else ('build', 'run', 'test')
        if argv[1] not in commands or kwargs.get('executable'):
            raise ValueError(f'wrong compiler role for {argv[1]}')
        flags = ['--internal-verify-lowered'] if pair.verify_lowered and not llvm else []
        argv = [pair.llvm if llvm else pair.native, argv[1], *flags, *argv[2:]]
        print(f'core command: {kwargs["cwd"]} {shlex.join(map(str, argv))}', flush=True)
    result = subprocess.run(argv, **kwargs)
    core_casebook.observe(result, kwargs)
    if isinstance(pair, Compilers):
        stderr = result.stderr or ''
        if isinstance(stderr, bytes):
            stderr = stderr.decode(errors='replace')
        if re.search(r'^unported:', stderr, re.M):
            raise AssertionError(stderr.strip())
    return result


def run_command(argv, *, cwd, timeout, **kwargs):
    # heavy.sh caps affinity but scoped tests still share CPUs and I/O. Keep
    # the quiet-host budget, allowing for oversubscription up to the case wall cap.
    load = os.getloadavg()[0]
    cpus = len(os.sched_getaffinity(0))
    deadline = min(300, timeout * max(1, load / cpus))
    try:
        return invoke(argv, cwd=cwd, timeout=deadline, **kwargs)
    except subprocess.TimeoutExpired as exc:
        exc.add_note(f'cwd: {cwd}; base timeout: {timeout}s; 1-min load: {load:.2f}; allowed CPUs: {cpus}')
        raise


def run_kova(argv, *, cwd, **kwargs):
    """Run a compiler action with a fixture or source path before any program args."""
    if argv[1] in ('build', '--internal-llvm'):
        argv = [*argv[:2], '--out-dir=.', *argv[2:]]
    if argv[1] == 'test':
        kwargs['env'] = dict(kwargs.get('env', os.environ), KOVA_TEST_FRESH='1')
    end = argv.index('--', 2) if '--' in argv[2:] else len(argv)
    raw = Path(cwd) / argv[end - 1]
    target = source_target(raw)
    if target != raw:
        argv = [*argv[:end - 1], str(Path(argv[end - 1]) / target.name), *argv[end:]]
    result = run_command(argv, cwd=cwd, **kwargs)
    result.stderr = without_package_banner(result.stderr, argv[end - 1], cwd)
    return result


def fixture_program(source):
    return program_name(source_target(source))


def loc_main(kova, out, env, report, llvm_build):
    source = out / 'loc-source'
    shutil.copytree(ROOT / LOC, source)
    root = loc_fixture(out)
    inputs = (([root], '1', 0, LOC_TABLE.encode(), b''),
              ([root], '3', 0, LOC_TABLE.encode(), b''),
              ([], '1', 2, b'', 'usage: loc [--json] DIR…\n'.encode()),
              ([root], '0', 2, b'', b'loc: LOC_WORKERS must be a positive integer\n'))
    for flag in ('--internal-checked-heap', '--sanitize'):
        path = out / f'loc-{flag[2:]}'
        path.mkdir()
        previous = set(report.iterdir())
        built = run_kova([kova, 'build', flag, source], cwd=path, capture_output=True, env=env, timeout=60)
        assert built.returncode == 0, built
        record, = set(report.iterdir()) - previous
        row = json.loads(record.read_bytes())
        assert row['built'] and row['nonempty_roots'] == [True], row
        assert row['closure_complete'] and not row['gaps'] and row['checked_entries'] > 0, row
        artifacts = [path / 'loc']
        artifacts.append(llvm_build(source, artifacts[0], [flag]))
        for exe in artifacts:
            for argv, workers, status, stdout, stderr in inputs:
                ran = run_command([exe, *argv], cwd=exe.parent, env=dict(env, LOC_WORKERS=workers),
                                  capture_output=True, timeout=30)
                assert outcome(ran) == (status, stdout, stderr), (exe, workers, ran)
        print(f'core: LOC {flag}: {row["covered_checked_entries"]}/{row["checked_entries"]} entries; '
              'one and three workers and argument errors agree with LLVM')


def c_program_export(kova, out, env, report):
    source = ROOT / 'tools/core_cases/c_program_export'
    for flags, runtime in ((['--sanitize'], {'sanitized': 'address'}),
                           (['--internal-checked-heap'], {'checked_heap': {}}),
                           ([], {'plain': {}})):
        before = set(report.iterdir())
        ran = run_kova([kova, 'run', *flags, source], cwd=out, env=env, capture_output=True, timeout=60)
        record, = set(report.iterdir()) - before
        row = json.loads(record.read_bytes())
        assert row['link'] == 'system' and row['runtime'] == runtime, row
        assert row['closure_complete'] and not row['gaps'], row
        assert any(e['key'].endswith('6:answer') for e in row['reached']), row
        assert any(k.startswith('export:') and k.endswith('6:answer') for k in row['recipes']), row
        assert outcome(ran) == (0, b'', b''), (ran, row)
        assert row['built'] and row['exit_status'] == 0, row


def c_values(kova, out, env, report):
    for source in (ROOT / 'tests/cases/c-abi/dev_ptr_read_bytes',
                   ROOT / 'tests/cases/c-abi/dev_ptr_read_string',
                   ROOT / 'tools/core_cases/c_records',
                   ROOT / 'tools/core_cases/c_indirect',
                   ROOT / 'tools/core_cases/c_nullable_pointers',
                   ROOT / 'tools/core_cases/c_varargs',
                   ROOT / 'tools/core_cases/c_record_results',
                   ROOT / 'tools/core_cases/c_contexts',
                   ROOT / 'tools/core_cases/c_packed_operands',
                   ROOT / 'tools/core_cases/c_record_pointers',
                   ROOT / 'tools/core_cases/discovery_foreign_operands'):
        for flag in ('--internal-checked-heap', '--sanitize'):
            before = set(report.iterdir())
            ran = run_kova([kova, 'run', flag, source], cwd=out, env=env, capture_output=True, timeout=60)
            record, = set(report.iterdir()) - before
            row = json.loads(record.read_bytes())
            status = 6 if source.name == 'discovery_foreign_operands' else 0
            assert outcome(ran) == (status, b'', b''), (ran, row)
            if status == 6:
                assert any(entry['key'].endswith('4:base') for entry in row['reached']), row
            assert row['built'] and row['nonempty_roots'] == [True], row
            assert row['closure_complete'] and not row['gaps'], row


def shipped_c(kova, out, env, report):
    source = ROOT / 'tests/cases/expressions/math_no_cache'
    cases = (('run', 'hosted', b'3.141592653589793\n'),
             ('test', 'hosted', b'pass  main.test.kova "half a turn"\n1 test: 1 passed, 0 failed\n'))
    for action, link, stdout in cases:
        before = set(report.iterdir())
        ran = run_kova([kova, action, '--release', '--internal-checked-heap', source], cwd=out,
                          env=env, capture_output=True, timeout=60)
        record, = set(report.iterdir()) - before
        row = json.loads(record.read_bytes())
        assert outcome(ran) == (0, stdout, b''), (ran, row)
        assert row['link'] == link, row
        assert row['closure_complete'] and not row['gaps'] and row['nonempty_roots'] == [True], row
        if action == 'test':
            assert row['test_executions'] == [True], row


def c_fault_site(kova, out, env, report):
    """A fault inside a C call reports that call's line (development trace). LLVM's image reports
    the same fault; its code has no rows in the PC table the line is read from, so it names no line."""
    source = ROOT / 'tools/core_cases/c_fault_site'
    heap = '--internal-checked-heap'
    want = (b'panic: read or write of freed memory (a block of 32 bytes allocated at src/main.kova:6:18)'
            b' at src/main.kova:14:12\n')
    before = set(report.iterdir())
    ran = run_kova([kova, 'run', heap, source, '--', 'stale'], cwd=out, env=env, capture_output=True, timeout=60)
    assert set(report.iterdir()) - before, ran
    record, = set(report.iterdir()) - before
    row = json.loads(record.read_bytes())
    assert row['tier'] == 'dev', row
    assert (ran.returncode, ran.stdout, ran.stderr.splitlines(keepends=True)[:1]) == (134, b'', [want]), ran
    path = out / 'c-fault-site-llvm'
    made = oracle(kova, path, source, env, flags=[heap])
    assert made.returncode == 0, made
    ran = run_command([path / fixture_program(source), 'stale'], cwd=path, capture_output=True, timeout=15)
    unsited = want.removesuffix(b' at src/main.kova:14:12\n') + b' at (unknown)\n'
    assert ran.returncode != 0 and ran.stderr.splitlines(keepends=True)[:1] == [unsited], ran
    print('core: C call fault site: core reports the C call line, LLVM the same fault')


def partial_large_record(kova, out, env, report, test_agreement):
    source = ROOT / 'tools/core_cases/partial_large_record'
    for flag in ('--internal-checked-heap', '--sanitize'):
        flags = ['--release', flag]
        before = set(report.iterdir())
        tested = run_kova([kova, 'test', *flags, source], cwd=out, env=env, capture_output=True, timeout=60)
        record, = set(report.iterdir()) - before
        receipt = json.loads(record.read_bytes())
        assert receipt['closure_complete'] and not receipt['gaps'], receipt
        assert receipt['test_executions'] == [True], receipt
        assert tested.returncode == 0 and test_counts(tested.stdout, 1), tested
        test_agreement(source, out / ('partial-large-record-' + flag[2:] + '-llvm'), tested, flags)


def group_error_tests(kova, out, env, report, test_agreement):
    """Errors that cross a pass group or mix error types: their own verdicts."""
    for name, count, failures in (
        ('pass_group_error', 3, ()),
        ('pass_mixed_errors', 2, (b'src/mixed.test.kova:40:9: Named.Message{ text: "named 2" }',
                                  b'src/mixed.test.kova:49:9: Code{ code: 3 }')),
    ):
        source = ROOT / 'tools/core_cases' / name
        for flag in ('--internal-checked-heap', '--sanitize'):
            before = set(report.iterdir())
            tested = run_kova([kova, 'test', flag, source], cwd=out, env=env, capture_output=True, timeout=120)
            record, = set(report.iterdir()) - before
            receipt = json.loads(record.read_bytes())
            assert receipt['closure_complete'] and not receipt['gaps'], receipt
            passed = count - len(failures)
            assert sorted(receipt['root_results']) == ['fail'] * len(failures) + ['pass'] * passed, receipt
            assert tested.returncode == (1 if failures else 0) and test_counts(tested.stdout, passed, len(failures)), tested
            assert all(b'through the `try` at ' + line in tested.stdout for line in failures), tested
            if flag == '--internal-checked-heap':
                test_agreement(source, out / (name.replace('_', '-') + '-llvm'), tested, [flag])
        print(f'core: {name}: {count} tests give their own verdicts')


def projected_take(kova, out, env, report, test_agreement):
    source = ROOT / 'tests/cases/native/dev_core_projected_take'
    for action, flag in (('test', '--internal-checked-heap'), ('build', '--sanitize')):
        path = out / f'projected-take-{action}'
        path.mkdir()
        before = set(report.iterdir())
        result = run_kova([kova, action, flag, str(source)], cwd=path, env=env, capture_output=True, timeout=60)
        records = set(report.iterdir()) - before
        assert len(records) == 1, result
        record, = records
        receipt = json.loads(record.read_bytes())
        assert result.returncode == 0, (result, receipt)
        assert receipt['closure_complete'] and receipt['checked_entries'] == receipt['covered_checked_entries'], receipt
        if action == 'test':
            assert receipt['test_executions'] == [True, True, True], receipt
            test_agreement(source, path.with_name(path.name + '-llvm'), result, [flag])
        else:
            result = run_command([path / fixture_program(source)], cwd=path, capture_output=True, timeout=15)
            assert outcome(result) == (0, b'', b''), result
        print(f'core: projected take {flag}: {receipt["checked_entries"]} entries covered, executed')


def tagged_owners(kova, out, env, report, test_agreement, llvm_build, execute):
    """Run the corpus oracles, including the intended failed try."""
    variants = (
        ('memory/mut_result', 'test', [True] * 19),
        ('errors/try_field_move', 'test', [True] * 4),
        ('memory/dev_boxed_drop_chain', 'test', [True] * 3),
        ('memory/dev_boxed_drop_chain', 'build', []),
        ('errors/dev_view_error_union', 'test', [True, True, False, True]),
    )
    for case, action, verdicts in variants:
        name = case.split('/')[-1]
        source = out / 'fixtures' / name
        if not source.exists():
            shutil.copytree(ROOT / 'tests/cases' / case, source)
        snapshot = (source / 'expected.txt').read_bytes()
        for tier in ('dev', 'release'):
            for runtime in ('--internal-checked-heap', '--sanitize'):
                flags = [*(['--release'] if tier == 'release' else []), runtime]
                path = out / f'{name}-{action}-{tier}-{runtime[2:]}'
                path.mkdir()
                before = set(report.iterdir())
                result = run_kova([kova, action, *flags, source], cwd=path, env=env, capture_output=True, timeout=60)
                records = set(report.iterdir()) - before
                assert len(records) == 1, (case, flags, result)
                r = json.loads(records.pop().read_bytes())
                assert r['built'] and r['closure_complete'] and r['checked_entries'] == r['covered_checked_entries'] > 0, r
                if action == 'test':
                    assert r['root_results'] == ['pass' if ok else 'fail' for ok in verdicts] and all(r['nonempty_roots']), r
                    want = int(not all(verdicts))
                    text = dev_test_snapshot(snapshot.split(b'exit: ', 1)[0], tier)
                    assert test_outcome(result) == (want, text, b''), result
                    test_agreement(source, path.with_name(path.name + '-llvm'), result, flags)
                else:
                    assert result.returncode == 0 and r['admitted_roots'] == ['main'] and r['nonempty_roots'] == [True], (result, r)
                    result = execute(path / name)
                    assert outcome(result) == (0, b'1222 2386092942 12\n', b''), result
                    assert untraced(outcome(execute(llvm_build(source, path / name, flags)))) == untraced(outcome(result)), result
                print(f'core: {name} {action} {tier} {runtime}: {r["checked_entries"]} entries covered, executed')


def writable_places(kova, out, env, report):
    """Writable bindings, including slice descriptors, reach the original storage."""
    def run(source, flag):
        path = out / f'{source.name}{flag}'
        path.mkdir()
        before = set(report.iterdir())
        made = run_kova([kova, 'build', flag, str(source)], cwd=path, env=env, capture_output=True, timeout=60)
        record, = set(report.iterdir()) - before
        receipt = json.loads(record.read_bytes())
        ran = run_command([path / fixture_program(source)], cwd=path, capture_output=True, timeout=15) if made.returncode == 0 else None
        return made, receipt, ran

    for source in (ROOT / 'tests/cases/native/dev_core_writable_let',
                   ROOT / 'tools/core_cases/optional_place_injection',
                   ROOT / 'tools/core_cases/writable_local_slice'):
        for flag in ('--internal-checked-heap', '--sanitize'):
            made, r, ran = run(source, flag)
            assert b'panic:' not in made.stderr and b'thread ' not in made.stderr, made
            assert made.returncode == 0 and r['closure_complete'], (made, r)
            assert outcome(ran) == (0, b'', b''), (source, flag, ran)
            print(f'core: {source.name} {flag}: {r["covered_checked_entries"]} entries covered, executed')


def hosted_traces(kova, out, env, report, test_agreement):
    # These cases have intentional panics. A failed test command alone does not
    # prove that the expected roots ran, or that they failed in the right frame.
    for case, variants, roots in (
        ('control-flow/iterators_plain_captures', (('dev', False), ('release', False)), 9),
        ('tooling/dev_trace', (('dev', False),), 8),
        ('tooling/dev_table_cleanup_trace', (('dev', False), ('dev', True)), 2),
    ):
        source = ROOT / 'tests/cases' / case
        default, _, dev = (source / 'expected.txt').read_bytes().partition(b'\ntest: dev\n')
        for tier, asan in variants:
            snapshot = dev if tier == 'dev' and dev else default
            stdout, marker, status = snapshot.partition(b'exit: ')
            assert marker and status.strip() == b'1', (case, tier, snapshot)
            runtime = 'asan' if asan else 'heap'
            flags = ['--sanitize' if asan else '--internal-checked-heap', *(['--release'] if tier == 'release' else [])]
            path = out / f'{source.name}-{tier}-{runtime}'
            shutil.copytree(source, path)
            before = set(report.iterdir())
            ran = run_kova([kova, 'test', *flags, '.'], cwd=path, capture_output=True, env=env, timeout=60)
            receipt, = set(report.iterdir()) - before
            row = json.loads(receipt.read_bytes())
            assert row['tier'] == tier, (ran, row)
            assert row['nonempty_roots'] == [True] * roots, row
            assert len(row['root_results']) == roots and set(row['root_results']) <= {'pass', 'fail'}, row
            assert test_outcome(ran) == (1, comparable_test_output(stdout), b''), (case, tier, ran)
            test_agreement(path, path.with_name(path.name + '-llvm'), ran, flags)
            print(f'core: {case} {tier} {runtime}: all {roots} hosted roots match the trace snapshot')


def task_panic_sites(kova, out, env, report):
    """A panic std raises in a task std spawned names the call from outside std, and one in
    a task record's cleanup names the spawn line, in every snapshotted run and on LLVM."""
    cleanup = ROOT / 'tests/cases/concurrency/task_cleanup_panic_site'
    for source in (ROOT / 'tests/cases/http/http_panic_site_task', cleanup):
        default, *variants = (source / 'expected.txt').read_bytes().split(b'\n\ntest: ')
        runs = [(['--release'], default)]
        for variant in variants:
            line, _, snapshot = variant.partition(b'\n')
            words = line.decode().split()
            runs.append((words[1:] if words[0] == 'dev' else ['--release', *words], snapshot))
        for flags, snapshot in runs:
            stdout, marker, status = snapshot.rstrip(b'\n').rpartition(b'exit: ')
            assert marker, (flags, snapshot)
            tier = 'release' if '--release' in flags else 'dev'
            path = out / f'{source.name}-{"-".join(f.lstrip("-") for f in flags)}'
            shutil.copytree(source, path)
            before = set(report.iterdir())
            ran = run_kova([kova, 'test', *flags, '.'], cwd=path, capture_output=True, env=env, timeout=60)
            receipt, = set(report.iterdir()) - before
            row = json.loads(receipt.read_bytes())
            assert row['tier'] == tier, (flags, row)
            got = ran.stdout.replace(str(kova).encode(), b'<kova>')
            assert (ran.returncode, got, ran.stderr) == (int(status), stdout, b''), (flags, ran)
            if source == cleanup and flags in (['--release'], []):
                path = out / f'{source.name}-{tier}-llvm'
                made = oracle(kova, path, source, env, tests=True, flags=flags)
                assert untraced((made.returncode, comparable_test_output(made.stdout))) == untraced((int(status), comparable_test_output(stdout))), (flags, made)
                # The runtime calls the run callback as a C function returning `bool`.
                ir = (path / IR_NAME).read_text()
                # Neither route's labels say so, but in this program only those callbacks have their address taken and
                # return a `bool`: one for each `spawn` in the source.
                addressed = set(re.findall(r'= getelementptr i8, ptr @([\w.]+), i64 0$', ir, re.M))
                callbacks = [line for line, name in re.findall(r'^(define [^\n]*?\bi1 @([\w.]+)\(.*)', ir, re.M) if name in addressed]
                spawns = sum(len(re.findall(r'\bspawn \w+\(', file.read_text())) for file in source.rglob('*.kova'))
                assert len(callbacks) == spawns > 0, (spawns, callbacks)
                assert all(line.startswith('define internal zeroext i1 ') for line in callbacks), callbacks
                # LLVM intrinsics are operations, not functions with a C calling convention.
                bare = re.search(r'^(?:define (?:internal|dso_local)|declare|  (?:%\w+ = )?call) '
                                 r'i(?:1|8|16) (?!@llvm\.).*', ir, re.M)
                assert not bare, f'a narrow result must be extended as C extends it: {bare[0]}'
        print(f'core: {source.name}: {len(runs)} runs name the line outside std')


@dataclass(frozen=True)
class Compilers(os.PathLike):
    """A native executable everywhere except the two explicit LLVM probes."""
    native: Path
    llvm: Path
    verify_lowered: bool = False

    def __fspath__(self):
        return str(self.native)

    __str__ = __fspath__


@cache
def oracle_clang():
    clang = shutil.which('clang')
    if not clang:
        raise ValueError('core: clang not found')
    return str(Path(clang).absolute())


def oracle(kova, path, source, env, *, tests=False, flags=(), timeout=60):
    """Only the compiler's probe command can produce/use the LLVM module."""
    path.mkdir(exist_ok=True)
    ir = path / IR_NAME
    ir.unlink(missing_ok=True)
    (path / LINK_MAP).unlink(missing_ok=True)
    # The LLVM side uses its own sibling runtime and std, never the native
    # side's snapshot, cache, report directory or LLVM trap settings.
    options = {k: v for k, v in env.items() if k != 'KOVA' and not k.startswith('KOVA_')}
    options.update(KOVA_INTERNAL_LLVM_IR=ir.name, KOVA_INTERNAL_LLVM_CLANG=oracle_clang(),
                   XDG_CACHE_HOME=str(path / 'llvm-cache'))
    if '--sanitize' in flags:  # A system link can say which C function each of the module's labels stands for.
        options['KOVA_INTERNAL_LLVM_LINK_MAP'] = LINK_MAP
    command = '--internal-llvm-tests' if tests else '--internal-llvm'
    made = run_kova([kova, command, *flags, str(source)], cwd=path, env=options,
                    llvm=True, capture_output=True, timeout=timeout)
    assert not ir.is_symlink() and ir.is_file() and ir.stat().st_size, (source, made)
    return made


def opaque_calls(path, *names):
    """Clang turns a libc call it recognizes into its own code, which the address sanitizer's interceptor never sees.
    So a sanitized module must call each of these functions, and only through a label that means nothing to Clang."""
    ir = (path / IR_NAME).read_text()
    labels = {name: label for label, _, name in map(str.partition, (path / LINK_MAP).read_text().splitlines(), itertools.repeat(' '))}
    for name in names:
        assert f'@{name}(' not in ir and not re.search(rf'call [^\n]*@llvm\.{name}\.', ir), f'{path}: Clang recognizes {name}'
        assert name in labels and re.search(rf'call \w+ @{re.escape(labels[name])}\(', ir), f'{path}: no opaque call of {name}'


def outcome(result):
    return result.returncode, result.stdout, result.stderr


# A development panic's stack trace: the LLVM probe's code has no rows in the PC table that the
# trace is read from, so an agreement with it compares the panic, not its frames.
_PANIC_FRAMES = re.compile(r'^ *(?:in [^\n]*|… \d+ frames?(?: in std)?)\n'.encode(), re.M)


def untraced(o):
    return tuple(_PANIC_FRAMES.sub(b'', x) if isinstance(x, bytes) else x for x in o)


def dev_test_snapshot(text, tier):
    return comparable_test_output(text, error_traces=tier != 'release')


def test_outcome(result):
    return result.returncode, comparable_test_output(result.stdout, scopes=True), result.stderr


def selected_pass(result, source, file, root):
    report = test_report(result.stdout)
    assert result.returncode == 0 and not result.stderr and report, result
    counts, rows = report
    assert counts.eligible is not None and len(rows) == 1, result
    row, = rows
    where = 'src/' if (source / 'kova.toml').is_file() else ''
    assert (row.status, row.label, row.details) == ('pass', f'{where}{file}.test.kova "{root}"', ()), result


def byte_text(kova, out, env, report):
    def action(source, *args, name):
        before = set(report.iterdir())
        made = run_kova([kova, *args, str(source)], cwd=out, env=env, capture_output=True, timeout=60)
        receipts = set(report.iterdir()) - before
        assert len(receipts) == 1, (name, made, receipts)
        r = json.loads(receipts.pop().read_bytes())
        print(f'core: {name}: {r["covered_checked_entries"]}/{r["checked_entries"]} reached entries covered')
        return made, r

    strings = ROOT / 'tests/cases/strings'
    case = out / 'fixtures' / 'dev_core_byte_text'
    shutil.copytree(strings / case.name, case)
    heap = '--internal-checked-heap'
    def require_built(made, r):
        assert made.returncode == 0 and r['built'] and r['closure_complete'], (made, r)

    for source, file, root in (
        (ROOT / 'tools/core_cases/octal_text', 'octal', 'octal interpolation keeps the full unsigned value'),
        (ROOT / 'tests/cases/effects/fs_walk', 'scan', 'the scan reports an unreadable directory and keeps going'),
    ):
        selection = f'--internal-test={root}'
        for flag in (heap, '--sanitize'):
            made, row = action(source, 'test', flag, selection, name=source.name)
            selected_pass(made, source, file, root)
            assert row['root_results'] == ['pass'], row
            require_built(made, row)
            llvm = oracle(kova, out / f'{source.name}-{flag[2:]}-llvm', source, env, tests=True, flags=(flag, selection))
            assert untraced(outcome(llvm)) == untraced(outcome(made)), llvm

    made, r = action(case, 'test', heap, name='byte text')
    require_built(made, r)
    assert r['test_executions'] == [True] and test_counts(made.stdout, 1) and not made.stderr, (made, r)
    made, r = action(case, 'run', '--sanitize', name='byte text ASan')
    require_built(made, r)
    assert r['exit_status'] == 0 and not (made.stdout or made.stderr), (made, r)

    numeric = out / 'fixtures' / 'dev_core_numeric_text'
    shutil.copytree(strings / numeric.name, numeric)
    for flag in (heap, '--sanitize'):
        made, r = action(numeric, 'run', flag, name='numeric text')
        require_built(made, r)
        assert r['exit_status'] == 0 and outcome(made) == (0, b'', b''), (made, r)
    for flags in ((heap,), ('--sanitize',)):
        path = out / ('numeric-text-llvm' + ('-asan' if flags == ('--sanitize',) else ''))
        made = oracle(kova, path, numeric, env, flags=flags)
        assert made.returncode == 0, made
        ran = run_command([path / fixture_program(numeric)], cwd=path, capture_output=True, timeout=15)
        assert outcome(ran) == (0, b'', b''), ran

    for name in ('compared_optional_record', 'compared_owner', 'byte_text_temporary', 'byte_text_owned_interp',
                 'byte_text_owned_view', 'byte_text_temp_interp', 'byte_text_custom_owner', 'byte_text_owned_len',
                 'compared_owner_lifetime', 'optional_format', 'optional_format_nested', 'owned_array_items',
                 'owned_array_item_failures'):
        temp = out / 'fixtures' / name
        shutil.copytree(ROOT / 'tools/core_cases' / name, temp)
        for flag in (heap, '--sanitize'):
            made, r = action(temp, 'run', flag, name=name)
            require_built(made, r)
            assert r['exit_status'] == 0 and outcome(made) == (0, b'', b''), (made, r)
            path = out / f'{name}-llvm{flag}'
            made = oracle(kova, path, temp, env, flags=[flag])
            assert made.returncode == 0, made
            ran = run_command([path / name], cwd=path, capture_output=True, timeout=15)
            assert outcome(ran) == (0, b'', b''), ran

    # The result points into the descriptor's backing, not its argument home.
    # Inline arrays contain the actual items: a place-less one the result can
    # point into is copied to a home the facts hold to the end of the
    # expression, never to a call-scoped one.
    for name in ('byte_text_view_argument', 'inline_view_argument'):
        fixture = out / 'fixtures' / name
        shutil.copytree(ROOT / 'tools/core_cases' / name, fixture)
        for flag in (heap, '--sanitize'):
            made, r = action(fixture, 'run', flag, name=name)
            require_built(made, r)
            assert r['exit_status'] == 0 and outcome(made) == (0, b'', b''), (made, r)
            path = out / (name + '-llvm' + ('-asan' if flag == '--sanitize' else ''))
            made = oracle(kova, path, fixture, env, flags=(flag,))
            assert made.returncode == 0, made
            ran = run_command([path / name], cwd=path, capture_output=True, timeout=15)
            assert outcome(ran) == (0, b'', b''), ran

    for source, first in (
        (strings / 'dev_core_byte_bounds', b'panic: index 2 is out of range for a length of 2 at main.kova:2:16'),
        (strings / 'dev_core_text_range', b'panic: slice [3..=2] is out of range for a length of 2 at main.kova:2:16'),
        (ROOT / 'tools/core_cases/empty_array_bounds', b'panic: index 0 is out of range for a length of 0 at src/main.kova:7:13'),
    ):
        name = source.name
        made, r = action(source, 'build', heap, name=name)
        assert made.returncode == 0 and r['built'], (made, r)
        ran = run_command([out / fixture_program(source)], cwd=out, capture_output=True, timeout=15)
        assert ran.returncode == -signal.SIGABRT and ran.stderr.splitlines()[0] == first, ran

    made, r = action(ROOT / 'bench/sort/kova', 'build', heap, name='sort-main')
    assert made.returncode == 0 and r['built'], (made, r)
    ran = run_command([out / 'sort'], cwd=out, capture_output=True, timeout=60)
    assert (ran.returncode, ran.stdout, ran.stderr) == (0, bench_output('sort'), b''), ran


def addressed_outputs(kova, out, env, report, test_agreement):
    def test(case, flags):
        before = set(report.iterdir())
        made = run_kova([kova, 'test', *flags, '.'], cwd=case, env=env, capture_output=True, timeout=60)
        receipts = set(report.iterdir()) - before
        assert len(receipts) == 1, (case, made, receipts)
        return made, json.loads(receipts.pop().read_bytes())

    # Mutations through the returned pointer must reach the original caller's cell.
    fixture = out / 'addressed_output'
    shutil.copytree(ROOT / 'tools/core_cases' / fixture.name, fixture)
    for flag in ('--internal-checked-heap', '--sanitize'):
        flags = ['--release', flag]
        new, r = test(fixture, flags)
        assert new.returncode == 0 and test_counts(new.stdout, 6) and not new.stderr, new
        assert r['test_executions'] == [True] * 6, (new, r)
        test_agreement(fixture, out / ('addressed-output-llvm' + flag), new, flags)

    # A place returned from a read view of an item, then held by writable lets.
    case = out / 'borrowed_through_names'
    shutil.copytree(ROOT / 'tests/cases/memory' / case.name, case)
    flags = ['--release', '--internal-checked-heap']
    new, r = test(case, flags)
    assert new.returncode == 0 and test_counts(new.stdout, 8) and not new.stderr, new
    assert r['test_executions'] == [True] * 8, (new, r)
    if not kova.native.samefile(kova.llvm):
        # "a call reads one field of an item and changes another through a name": the old
        # compilers lose this write, so a comparison with one leaves that test and its helpers out.
        source = case / 'places.test.kova'
        text = source.read_text()
        source.write_text(text[:text.index('struct Card {')] + text[text.index('struct Leaf {'):])
        new, _ = test(case, flags)
        assert new.returncode == 0 and test_counts(new.stdout, 7) and not new.stderr, new
    test_agreement(case, out / 'borrowed-through-names-llvm', new, flags)


BORROWED_CALL_RESULTS = (
    ('tests/cases/memory/read_view_disjoint_fields', 6),
    ('tests/cases/tooling/cleanup', 28),
    ('tests/cases/native/native_held_list_item_read_view_result', 2),
    ('tests/cases/native/native_nullable_view_callee', 6),
    ('tests/cases/native/native_nullable_view_forward', 4),
    ('tests/cases/native/native_nested_optional_view_address', 4),
    ('tests/cases/native/native_nullable_stored_view', 4),
    ('tools/core_cases/borrowed_index_backing', 5),
)


def borrowed_call_results(kova, out, env, report, test_agreement):
    # A borrowed formal takes the checked place, not a snapshot. These cases
    # keep the resulting views live across other reads and writes. A cleanup
    # likewise runs at the value's own place, including a raw take discarded
    # in std (a list's items, a map's, a handle map's slots, a mutex's value)
    # and the items std moves before it drops the rest (keep_where, sort).
    for case, roots in BORROWED_CALL_RESULTS:
        source = ROOT / case
        snapshot = (source / 'expected.txt').read_bytes().split(b'\n\n', 1)[0]
        stdout, status = snapshot.rsplit(b'exit: ', 1)
        expected = (int(status), stdout, b'')
        for tier in ('release', 'dev'):
            for flag in ('--internal-checked-heap', '--sanitize'):
                path = out / f'{source.name}-{tier}-{flag[2:]}'
                shutil.copytree(source, path)
                flags = [flag, *(['--release'] if tier == 'release' else [])]
                before = set(report.iterdir())
                ran = run_kova([kova, 'test', *flags, '.'], cwd=path, env=env, capture_output=True, timeout=60)
                assert outcome(ran) == expected, (case, flags, ran)
                record, = set(report.iterdir()) - before
                receipt = json.loads(record.read_bytes())
                assert receipt['tier'] == tier, receipt
                assert receipt['nonempty_roots'] == [True] * roots and receipt['root_results'] == ['pass'] * roots, receipt
                assert receipt['built'] and receipt['closure_complete'] and not receipt['gaps'], receipt
                test_agreement(path, path.with_name(path.name + '-llvm'), ran, flags)
        print(f'core: {case}: {roots} roots agreed in both tiers under the checking heap and ASan')


def iteration_heap(kova, out, fixtures):
    receipts = {}
    for case in (*fixtures, 'bench/set/kova'):
        new = launch(kova, out / 'iteration-heap', case)
        image = new['image']
        assert new['verdict'] == 'pass' and image['closure_complete'], new
        assert image['covered_checked_entries'] == image['checked_entries'] > 0, image
        receipts[case] = new
        print(f'core: {case}: {image["checked_entries"]} entries covered under the checking heap, its snapshot matched')
    return receipts


ITERATION_OWNING = ('dev_core_empty_record', 'dev_core_empty_array_run', 'dev_core_empty_array_cleanup',
                    'dev_core_owned_walk', 'native_shape_own_items_run', 'dev_core_forward_run_try',
                    'native_iterator_descriptor', 'dev_core_iterator_record_backing',
                    'native_shape_set_items_string_view', 'owned_record_field_views',
                    'dev_core_list_backed_run', 'native_owning_ingest', 'dev_core_written_order', 'dev_core_ingest_edges',
                    'lines_in_range_reads_index', 'native_shape_split_in_lines_map_put', 'native_shape_lines_return_view')
ITERATION_CASES = (*ITERATION_OWNING, 'dev_core_chunk_walk', 'dev_core_text_walk_exits', 'dev_core_descriptor_walk',
                   'dev_core_entries_nested', 'dev_core_delegated_exits', 'dev_core_temporary_run',
                   'dev_core_forwarded_captures', 'dev_core_run_endpoints', 'dev_core_chunk_fault',
                   'lines_optional_struct', 'native_shape_entries_in_entries', 'native_iterator_spend_break',
                   'map_entries_nested_range', 'set_items_in_range_reads_index', 'dev_core_owner_array_fields',
                   'values_optrec_literal_store')


def iteration_cases(kova, out, env, report, test_agreement):
    heaps = iteration_heap(kova, out, tuple('native/' + case for case in ITERATION_CASES))
    for case in ITERATION_CASES:
        copy = out / f'iteration-asan-{case}'
        shutil.copytree(ROOT / 'tests/cases/native' / case, copy)
        snapshot = (copy / 'expected.txt').read_bytes().split(b'\n\n', 1)[0].rstrip()
        output, status = snapshot.rsplit(b'exit: ', 1)
        tier = [] if case.startswith('dev_') else ['--release']
        if case in ITERATION_OWNING:
            heap = heaps['native/' + case]
            made = oracle(kova, copy.with_name(copy.name + '-heap-llvm'), copy, env, tests=True,
                          flags=[*tier, '--internal-checked-heap'])
            assert untraced(outcome(made)) == untraced((heap['status'], heap['stdout'].encode(), heap['stderr'].encode())), (case, made)
        flags = ['--sanitize', *tier]
        before = set(report.iterdir())
        tested = run_kova([kova, 'test', *flags, '.'], cwd=copy, env=env, capture_output=True, timeout=60)
        assert outcome(tested) == (int(status), output, b''), (case, tested)
        record, = set(report.iterdir()) - before
        r = json.loads(record.read_bytes())
        assert r['test_executions'] and all(r['test_executions']), r
        assert r['closure_complete'] and r['checked_entries'] == r['covered_checked_entries'], r
        test_agreement(copy, copy.with_name(copy.name + '-llvm'), tested, flags)
        print(f'core: {case} ASan: {r["checked_entries"]} entries, {len(r["test_executions"])} roots executed')


def json_and_hello(kova, out, env, report, llvm_build, test_agreement):
    """The written sources, original snapshots and whole requested images."""
    heap = ['--internal-checked-heap']
    release = [*heap, '--release']
    hello = out / 'hello'
    shutil.copytree(ROOT / 'tests/cases/programs/hello', hello)
    encoding = out / 'json-cases'
    shutil.copytree(ROOT / 'tests/cases/encoding/json', encoding)
    benchmark = out / 'bench-json' / 'kova'
    shutil.copytree(ROOT / 'bench/json/kova', benchmark)

    def compile_row(label, source, action, flags, verdicts):
        path = out / f'{label}-{action}'
        path.mkdir()
        before = set(report.iterdir())
        result = run_kova([kova, action, *flags, source], cwd=path, env=env, capture_output=True, timeout=60)
        assert set(report.iterdir()) - before, (label, result)
        record, = set(report.iterdir()) - before
        row = json.loads(record.read_bytes())
        assert result.returncode == int('fail' in verdicts), (label, result, row['gaps'])
        assert row['nonempty_roots'] == [True] * len(verdicts), row
        assert row['requested_roots'] == row['admitted_roots'], row
        if action == 'test':
            assert row['root_results'] == verdicts, row
        else:
            assert row['built'], row
        assert row['closure_complete'] and not row['gaps'] and not row['unresolved'], row
        assert row['checked_entries'] == row['covered_checked_entries'] > 0, row
        print(f'core: {label} {action}: {row["checked_entries"]} checked entries, '
              f'{row["generated_entries"]} recipes, {len(verdicts)} root(s)')
        return path, result

    def test_row(label, case, flags, verdicts):
        snapshot = (case / 'expected.txt').read_bytes().split(b'\n\n', 1)[0]
        expected, status = snapshot.rsplit(b'exit: ', 1)
        path, ran = compile_row(label, case, 'test', flags, verdicts)
        assert test_outcome(ran) == (int(status), comparable_test_output(expected), b''), (label, ran)
        test_agreement(case, path.with_name(path.name + '-llvm'), ran, flags)

    test_row('json_error_literal', ROOT / 'tests/cases/encoding/json_error_literal', release, ['pass', 'pass', 'fail'])
    test_row('hello', hello, release, ['pass'] * 4)
    test_row('encoding-json', encoding, release, ['pass'] * 10)
    test_row('encoding-json-asan', encoding, ['--release', '--sanitize'], ['pass'] * 10)

    for label, source, name, flags in (('hello', hello, fixture_program(hello), release),
                                       ('json-main', benchmark, 'json', heap)):
        new, _ = compile_row(label, source, 'build', flags, ['pass'])
        binaries = [new / name, llvm_build(source, new / name, flags)]
        for binary in binaries:
            def run(options, sink=subprocess.PIPE):
                return outcome(run_command([binary], cwd=binary.parent, env=options,
                                           stdout=sink, stderr=subprocess.PIPE, timeout=120))

            if source == benchmark:  # The program itself asserts the round trip and checksum.
                assert run(env) == (0, b'', b''), binary
            else:
                assert run(env) == (0, b'hello, world\n', b''), binary
                with open('/dev/full', 'wb') as full:
                    assert run(env, full) == (1, None, b'no space left on the device\n'), binary
                assert run(dict(env, HOME='', XDG_CACHE_HOME='')) == (0, b'hello, world\n', b''), binary


def collections(kova, out, env, report, llvm_build, test_agreement):
    """Exercise the unchanged checksums and snapshots, and agree with LLVM."""
    rows = [(f'bench/{name}/kova', name) for name in ('map', 'lru', 'trees', 'set')]
    rows += [(case, None) for case in ('collections/map_reserved', 'collections/set',
                                      'collections/handle_map', 'programs/lru', 'collections/written_map_key')]
    rows.append(('native/dev_core_recursive_tree', 'dev_core_recursive_tree'))
    rows.sort(key=lambda row: row[0].startswith('bench/'))
    failures = []
    for label, artifact in rows:
        is_bench = label.startswith('bench/')
        source = ROOT / (label if is_bench else 'tests/cases/' + label)
        action = 'build' if artifact else 'test'
        if artifact:
            artifact = fixture_program(source)
        flags = ['--internal-checked-heap'] + ([] if artifact else ['--release'])
        if artifact:
            expected = (1, b'', b'f\n')  # The checked error follows the cleanup assertions.
        else:
            stdout, status = (source / 'expected.txt').read_bytes().split(b'\n\n', 1)[0].rsplit(b'exit: ', 1)
            expected = (int(status), comparable_test_output(stdout), b'')
        path = out / f'collections-{label.replace("/", "-")}'
        path.mkdir()
        copied = path / 'source' / source.name
        shutil.copytree(source, copied)
        before = set(report.iterdir())
        ran = run_kova([kova, action, *flags, copied], cwd=path, env=env, capture_output=True, timeout=60)
        records = set(report.iterdir()) - before
        if len(records) != 1:
            failures.append((label, outcome(ran)))
            continue
        record, = records
        r = json.loads(record.read_bytes())
        reasons = ', '.join(sorted({g['reason'] for g in r['gaps']}))
        print(f'core: {label}: {r["covered_checked_entries"]}/{r["checked_entries"]} checked, '
              f'{r["generated_entries"]} recipes, {len(r["requested_roots"])} roots, '
              f'{"closed" if r["closure_complete"] else "incomplete"} ({reasons or "no gaps"})', flush=True)
        if artifact and r['built']:
            ran = run_command([path / artifact], cwd=path, env=env, capture_output=True, timeout=120)
        actual = test_outcome(ran) if action == 'test' else outcome(ran)
        if is_bench:
            matches = actual == (0, bench_output(artifact), b'')
        elif artifact:
            matches = actual[:2] == expected[:2] and error_stderr(actual[2], expected[2], 'dev')
        else:
            matches = actual == expected
        if (not matches or r['requested_roots'] != r['admitted_roots'] or
                not all(r['nonempty_roots']) or not r['nonempty_roots'] or
                (action == 'test' and not all(v in ('pass', 'fail', 'expected_panic') for v in r['root_results'])) or
                not r['closure_complete'] or r['gaps']):
            failures.append((label, outcome(ran)))
        elif artifact:
            binary = llvm_build(copied, path / artifact, flags)
            llvm = run_command([binary], cwd=binary.parent, env=env, capture_output=True, timeout=120)
            assert untraced(outcome(llvm)) == untraced(actual), (label, llvm)
        else:
            test_agreement(copied, path.with_name(path.name + '-llvm'), ran, flags)
    assert not failures, failures


def equality_entry_suffix(owner):
    label = f'{owner} == {owner}'
    return f'{len(owner)}:{owner}{len(label)}:{label}'


def collection_controls(kova, out, env, report, test_agreement):
    # Include a cross-map lookup with the same index live in both maps, so it
    # must fail on its generation check, not on the slot bound.
    for case, root, file, verdict, key_type in (
        ('written_map_key', 'equal hashes still distinguish distinct keys', 'key', 'pass', 'Key'),
        ('map', 'keys whose hashes collide are found, removed and put again', 'table', 'pass', 'Clash'),
        ('map', 'a map of strings to lists owns its keys and values', 'map', 'pass', None),
        ('map_optional_owner', 'borrowed map values compare with both present and absent list owners', 'probe', 'pass', None),
        ('handle_map_other', 'a handle of another handle map panics at m.at(h)', 'other', 'expected_panic', None),
        ('set', 'Set.from moves its inputs, keeping the first equal item and the add order', 'ordered', 'pass', None),
        ('set', 'set intersection and difference keep survivors in order without clones', 'ordered', 'pass', None),
    ):
        source = (ROOT / 'tests/cases/collections' / case).resolve()
        for flag in ('--internal-checked-heap', '--sanitize'):
            selection = f'--internal-test={root}'
            flags = [flag, '--release']
            before = set(report.iterdir())
            ran = run_kova([kova, 'test', *flags, selection, source], cwd=out, env=env, capture_output=True, timeout=60)
            selected_pass(ran, source, file, root)
            record, = set(report.iterdir()) - before
            r = json.loads(record.read_bytes())
            assert r['nonempty_roots'] == [True] and r['root_results'] == [verdict], r
            assert r['closure_complete'] and r['checked_entries'] == r['covered_checked_entries'] > 0, r
            if key_type:
                reached = {e['key'] for e in r['reached'] if e['covered']}
                owner = f'{len(key_type)}:{key_type}'
                assert any(k.endswith(equality_entry_suffix(key_type)) for k in reached), reached
                assert any(k.endswith(owner + '4:hash') for k in reached), reached
            if case in ('written_map_key', 'map_optional_owner'):
                test_agreement(source, out / f'{case}-{flag[2:]}-llvm', ran, [*flags, selection])
            print(f'core: {case} {flag}: 1 {verdict}, {r["covered_checked_entries"]} checked', flush=True)


def lazy_temporaries(kova, out, env, report):
    """A temporary taken in a lazy operand lives to the end of its full
    expression, behind a live flag for the skipped edge: the case is admitted
    whole and matches its snapshot."""
    case = ROOT / 'tests/cases/expressions/short_circuit_temporary_cleanup'
    path = out / 'lazy-temporaries'
    shutil.copytree(case, path)
    before = set(report.iterdir())
    ran = run_kova([kova, 'test', '--release', '--internal-checked-heap', '.'], cwd=path,
                      env=env, capture_output=True, timeout=60)
    record, = set(report.iterdir()) - before
    row = json.loads(record.read_bytes())
    assert not row['gaps'] and row['closure_complete'], (ran, row['gaps'])
    snapshot, status = (path / 'expected.txt').read_bytes().split(b'\n\n', 1)[0].rsplit(b'exit: ', 1)
    assert outcome(ran) == (int(status), snapshot, b''), ran


def result_view_layout(kova, out, env, report):
    """Read a stored owning result and pass it to a borrowed formal."""
    source = ROOT / 'tools/core_cases/result_view_layout'
    path = out / 'result-view-layout'
    path.mkdir()
    before = set(report.iterdir())
    ran = run_kova([kova, 'run', '--internal-checked-heap', source], cwd=path, env=env, capture_output=True, timeout=60)
    record, = set(report.iterdir()) - before
    row = json.loads(record.read_bytes())
    assert row['closure_complete'] and not row['gaps'] and not row['unresolved'], row
    assert outcome(ran) == (0, b'', b''), ran


def discovery_callable_targets(kova, out, env, report):
    fixtures = (
        ('discovery_through_gaps', {'5:first', '5:limit'}),
        ('discovery_callback_endian', {'6:result', '9:with_byte'}),
    )
    for (name, targets), flags in itertools.product(
            fixtures, (['--internal-checked-heap'], ['--release', '--internal-checked-heap'], ['--sanitize'])):
        source = ROOT / 'tools/core_cases' / name
        before = set(report.iterdir())
        ran = run_kova([kova, 'run', *flags, source], cwd=out, env=env, capture_output=True, timeout=30)
        record, = set(report.iterdir()) - before
        row = json.loads(record.read_bytes())
        assert row['closure_complete'] and not row['unresolved'], row
        assert all(any(entry['key'].endswith(target) for entry in row['reached']) for target in targets), row
        # This probe also reaches the separate endian family through the
        # inner callback. Keep proving that edge even if endian is not built.
        if name == 'discovery_callback_endian':
            assert {'endian:u32:from_big_endian', 'endian:u32:to_big_endian'} <= set(row['recipes']), row
        assert not row['gaps'] and row['built'], (ran, row)
        assert outcome(ran) == (6, b'', b'') and row['exit_status'] == 6, (ran, row)


def discovery_clone(kova, out, env, report):
    source = ROOT / 'tools/core_cases/discovery_clone'
    for flags in ([], ['--release']):
        before = set(report.iterdir())
        ran = run_kova([kova, 'run', '--internal-checked-heap', *flags, source], cwd=out,
                          env=env, capture_output=True, timeout=30)
        records = set(report.iterdir()) - before
        assert len(records) == 1, (ran, records)
        row = json.loads(records.pop().read_bytes())
        assert row['closure_complete'] and not row['unresolved'], (ran, row)
        assert any(entry['key'].endswith('4:Hook5:clone') for entry in row['reached']), row
        assert any(key.startswith('clone:?') for key in row['recipes']), row
        assert not row['gaps'] and row['built'], row
        assert outcome(ran) == (6, b'', b'') and row['exit_status'] == 6, (ran, row)


def discovery_owned_operands(kova, out, env, report, llvm_build, execute):
    fixtures = (
        ('discovery_clone_temporary', {'4:make', '4:Hook5:clone'}, None, set()),
        ('discovery_dynamic_format', {'5:Token6:format'}, None, set()),
        ('discovery_derived_equality', {equality_entry_suffix('Token')}, None, set()),
        ('discovery_iterator_signature', {'7:numbers', '6:second'}, None, set()),
    )
    for (name, targets, gap, unresolved), flag in itertools.product(
            fixtures, ('--internal-checked-heap', '--sanitize')):
        source = ROOT / 'tools/core_cases' / name
        before = set(report.iterdir())
        ran = run_kova([kova, 'run', flag, source], cwd=out, env=env, capture_output=True, timeout=30)
        record, = set(report.iterdir()) - before
        row = json.loads(record.read_bytes())
        assert row['closure_complete'] == (not unresolved), row
        assert {edge['reason'] for edge in row['unresolved']} == unresolved, row
        assert all(any(entry['key'].endswith(target) for entry in row['reached']) for target in targets), row
        if gap is None:
            assert not row['gaps'] and row['built'], row
            if name == 'discovery_iterator_signature':
                assert any(key.startswith('pass:') for key in row['recipes']), row
            assert outcome(ran) == (6, b'', b'') and row['exit_status'] == 6, (ran, row)
            if name == 'discovery_iterator_signature':
                artifact = llvm_build(source, out / f'{name}-{flag[2:]}' / name, [flag])
                assert outcome(execute(artifact)) == outcome(ran), ran
            continue
        assert gap in {item['reason'] for item in row['gaps']}, row
        assert ran.returncode == 1 and 'not-supported' in diagnostic_codes(ran.stderr, 'error'), ran
        assert not row['built'], row


def copied_view_address(kova, out, env, report):
    # The checker refuses `ptr::of` of a part of a copied view (borrow-copy),
    # so the lookup takes its address through a writable view.
    source = ROOT / 'tests/cases/collections/map_optional_record_view'
    before = set(report.iterdir())
    ran = run_kova([kova, 'test', '--release', '--internal-checked-heap', source], cwd=out,
                      env=env, capture_output=True, timeout=30)
    record, = set(report.iterdir()) - before
    row = json.loads(record.read_bytes())
    assert not row['gaps'] and row['built'], (ran, row)
    assert ran.returncode == 0 and row['root_results'] == ['pass', 'pass'], (ran, row)


def discovery_witness(kova, out, env, report):
    source = ROOT / 'tools/core_cases/discovery_witness'
    before = set(report.iterdir())
    ran = run_kova([kova, 'run', '--internal-checked-heap', source], cwd=out, env=env, capture_output=True, timeout=30)
    record, = set(report.iterdir()) - before
    row = json.loads(record.read_bytes())
    assert row['closure_complete'] and not row['unresolved'], (ran, row)
    assert any(entry['key'].endswith('3:One6:format') for entry in row['reached']), row
    assert any(key.startswith('witness:') for key in row['recipes']), row
    assert any(key.startswith('literal:') for key in row['recipes']), row
    assert not row['gaps'], row
    assert outcome(ran) == (0, b'', b'') and row['exit_status'] == 0, (ran, row)


def file_and_clock(kova, out, env, report):
    cases = ROOT / 'tests/cases/effects'
    rows = (
        ('dev_core_file_read', 'test', (), 1),
        ('dev_core_file_read', 'run', ('file.txt',), 0),
        ('dev_core_walk', 'test', (), 3),
        ('dev_core_clock_bindings', 'test', (), 3),
        ('dev_core_sim_test_root', 'test', ('--seed=7',), 3),
        ('dev_core_run_copy', 'test', (), 2),
    )
    existing = (
        ('read_all_limit', 'real files give the whole result within the limit, otherwise TooLarge'),
        ('fs_walk', 'a sorted pre-order scan, links and path spelling on the real disk'),
        ('fs_walk', 'swapping a child or renaming its parent on the real disk'),
    )
    rows += tuple((case, 'test', ('--internal-test=' + root,), 1) for case, root in existing)
    for i, (case, action, args, roots) in enumerate(rows):
        path = out / f'files-{case}-{i}'
        source = ROOT / 'tests/cases/tooling' / case if case == 'dev_core_run_copy' else cases / case
        shutil.copytree(source, path)
        for flag in ('--internal-checked-heap', '--sanitize'):
            before = set(report.iterdir())
            if action == 'test':
                argv, data = [*args, '.'], b''
            else:
                argv, data = ['.', '--', *args], (path / 'stdin.txt').read_bytes()
            ran = run_kova([kova, action, flag, *argv], cwd=path, input=data, capture_output=True,
                              env=dict(env, TMPDIR=str(path)), timeout=60)
            records = set(report.iterdir()) - before
            assert len(records) == 1, (case, action, flag, ran, records)
            row = json.loads(records.pop().read_bytes())
            assert not row.get('decline'), (ran, row)
            assert ran.returncode == 0 and ran.stderr == b'', (case, flag, ran, row)
            assert row['built'] and row['closure_complete'] and not row['gaps'], row
            if action == 'test':
                assert row['test_executions'] == [True] * roots, (ran, row)
            else:
                assert row['exit_status'] == 0, row


    mismatch = ROOT / 'tests/cases/concurrency/simulated'
    path = out / 'files-wrong-world'
    shutil.copytree(mismatch, path)
    # A drop names where it happens: a world's drop panic as the function returns names
    # that `return`, the line its frame shows, not that function's caller.
    for selected, expected, tiers in (
        ('a file the real OS opened, used through a simulated world',
         b'a file the real OS opened is used through a testing::World, another world', ([],)),
        ('a world dropped before a file it opened',
         b'is still open: open a file through an `io` that outlives it, or let the file go out of scope first'
         b' at src/simulated.test.kova:95:5\n', ([], ['--release'])),
    ):
        for tier in tiers:
            before = set(report.iterdir())
            ran = run_kova([kova, 'test', *tier, '--internal-checked-heap', '--internal-test=' + selected, '.'],
                              cwd=path, env=env, capture_output=True, timeout=60)
            record, = set(report.iterdir()) - before
            row = json.loads(record.read_bytes())
            assert row['root_results'] == ['fail'], (ran, row)
            assert ran.returncode == 1 and expected in ran.stdout and not ran.stderr, (selected, tier, ran, row)


def large_body(out):
    source = out / 'large_body'
    source.mkdir()
    # Separate simple statements keep checker recursion shallow while putting
    # more than 4096 occurrences, including scope and expression exits, in one body.
    (source / 'main.kova').write_text(
        'fn accumulate(n: u64) u64 {\n    var x: u64 = n\n'
        + '    x = x + n\n' * 1100
        + '    return x\n}\n\nfn main() {\n    if accumulate(3) != 3303 {\n'
        '        panic("large body total")\n    }\n}\n')
    return source


class Check:
    def __init__(self, kova, out):
        self.kova = kova
        self.out = out
        out.mkdir()
        report = out / 'reports'
        report.mkdir()
        env = os.environ.copy()
        env['KOVA_INTERNAL_BACKEND_REPORT'] = str(report)
        env['XDG_CACHE_HOME'] = str(out / 'cache')
        self.report = report
        self.env = env

    @staticmethod
    def execute(artifact, env=None, timeout=15, *, stdout=subprocess.PIPE):
        return run_command([artifact], cwd=artifact.parent, env=env, stdout=stdout,
                           stderr=subprocess.PIPE, timeout=timeout)

    def short(self, artifact, timeout=15):
        ran = self.execute(artifact, timeout=timeout)
        return ran.returncode, ran.stdout, ran.stderr.splitlines()[:1]

    def llvm_build(self, source, native, flags=(), timeout=60):
        path = native.parent.with_name(native.parent.name + '-llvm')
        made = oracle(self.kova, path, source, self.env, flags=flags, timeout=timeout)
        assert made.returncode == 0, (source, made)
        return path / native.name

    def agree(self, source, native, flags=(), timeout=60, run_timeout=15):
        other = self.llvm_build(source, native, flags, timeout)
        l9, llvm = (untraced(outcome(self.execute(artifact, timeout=run_timeout))) for artifact in (native, other))
        assert l9 == llvm, (source, l9, llvm)
        return other

    def test_agreement(self, source, path, native, flags=(), timeout=60):
        made = oracle(self.kova, path, source, self.env, tests=True, flags=flags, timeout=timeout)
        assert untraced(test_outcome(native)) == untraced(test_outcome(made)), (source, native, made)

    def build(self, case, tier, tool_fixture=False, heap=False, sanitize=False, source=None):
        path = self.out / (tier + '-' + case + ('-heap' if heap else '') + ('-asan' if sanitize else ''))
        path.mkdir()
        source = source or (ROOT / 'tools/core_cases' / case if tool_fixture else fixture(case))
        options = dict(self.env, KOVA_INTERNAL_LLVM_IR=str(path / 'must-not-write.ll'),
                       KOVA_INTERNAL_LLVM_CLANG='must-not-invoke-clang')
        before = set(self.report.iterdir())
        cmd = [self.kova, 'build', *(['--release'] if tier == 'release' else []),
               *(['--internal-checked-heap'] if heap else []), *(['--sanitize'] if sanitize else []), str(source)]
        made = run_kova(cmd, cwd=path, env=options, capture_output=True, timeout=30)
        assert not (path / 'must-not-write.ll').exists(), made
        records = set(self.report.iterdir()) - before
        assert len(records) == 1, (made, records)
        record, = records
        artifact = path / fixture_program(source)
        return made, json.loads(record.read_bytes()), artifact


def fixture(case):
    return ROOT / 'tests/cases/native' / ('dev_core_' + case)


PROGRAM_TESTS = (
    (LOC, 6),
    ('tests/cases/native/dev_core_loc_merge', 2),
    ('tests/cases/concurrency/dev_core_loc_jobs', 4),
    ('tests/cases/native/dev_core_lox_value_transfer', 1),
)
NUMERIC_TESTS = (
    ('tests/cases/control-flow/dev_core_switch', 6),
    ('tests/cases/native/dev_core_string_order', 2),
    ('tests/cases/native/dev_core_float_classify', 1),
    ('tests/cases/native/core_f32_numeric', 4),
    ('tests/cases/native/core_runs_numeric', 5),
    ('tests/cases/expressions/dev_core_leaf_math', 1),
    ('tests/cases/expressions/math_sqrt', 4),
    ('tests/cases/expressions/dev_core_vector_operators', 1),
    ('tests/cases/strings/core_numeric_display', 5),
)
PLACE_TESTS = (
    ('tests/cases/generics/dev_core_interface', 2),
    ('tests/cases/generics/dev_core_interface_nullable_origin', 1),
    ('tests/cases/generics/core_interface_nullable_receiver', 3),
    ('tests/cases/errors/core_borrowed_error_view_success', 2),
    ('tests/cases/effects/dev_core_interface_reader', 3),
    ('tests/cases/native/core_argument_backing', 6),
    ('tests/cases/native/core_packed_write_back', 4),
    ('tests/cases/memory/const_array_views', 3),
    ('tests/cases/memory/core_constant_view_results', 7),
    ('tests/cases/memory/core_projected_view_results', 7),
    ('tests/cases/memory/inline_array_projections', 6),
    ('tests/cases/native/core_in_temporary_homes', 7),
    ('tools/core_cases/pass_item_lifetime', 1),
    ('tests/cases/native/native_shape_result_borrowed_success', 1),
    ('tools/core_cases/borrowed_result_argument', 9),
    ('tools/core_cases/writable_result_bindings', 3),
)
OWNERSHIP_TESTS = (
    ('tests/cases/native/core_array_owners', 4),
    ('tests/cases/memory/array_owner_items', 6),
    ('tools/core_cases/wrapped_owner_reads', 8),
)
ITERATION_TESTS = (
    ('tests/cases/collections/heaps_nan', 8),
    ('tests/cases/concurrency/dev_core_channel_exits', 4),
    ('tests/cases/concurrency/core_task_retained_items', 3),
    ('tests/cases/concurrency/core_task_given_copies', 7),
)


def test_images(check, rows):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    test_agreement = check.test_agreement
    for case, roots in rows:
        source = ROOT / case
        for tier, instrument in itertools.product(([], ['--release']), ('--internal-checked-heap', '--sanitize')):
            flags = [*tier, instrument]
            before = set(report.iterdir())
            tested = run_kova([kova, 'test', *flags, source], cwd=out, env=env, capture_output=True, timeout=60)
            records = set(report.iterdir()) - before
            assert len(records) == 1, tested
            r = json.loads(records.pop().read_bytes())
            assert r['test_executions'] == [True] * roots, (tested, r)
            test_agreement(source, out / f'{source.name}{"".join(flags)}-llvm', tested, flags)
            assert tested.returncode == 0 and test_counts(tested.stdout, roots) and not tested.stderr, tested
            print(f'core: {source.name} {" ".join(flags)}: {roots} test roots agree with LLVM')


SCALAR_VERDICTS = {
    'scalar': (0, b'', []),
    'gap': (6, b'', []),  # Binary32 signature, formerly a coverage gap.
    'float_remainder_gap': (0, b'', []),
    'pass': (0, b'', []),
    'overflow': (-signal.SIGABRT, b'', [b'panic: integer overflow at main.kova:2:14']),
    'float_narrow': (-signal.SIGABRT, b'', [b'panic: conversion out of range at main.kova:4:12']),
    'bounds': (-signal.SIGABRT, b'', [b'panic: index 2 is out of range for a length of 2 at main.kova:3:16']),
}
OWNERSHIP_VERDICTS = {
    'list_cleanup': (0, b'', []),
    'recursive_tree': (1, b'', [b'f']),
}
ITERATION_VERDICTS = {
    'continuation': (0, b'', []),
    'recursive_range': (0, b'', []),
    'sort_capture': (0, b'', []),
    'mixed_binding': (0, b'', []),
}
PLACE_VERDICTS = {
    'null_test': (0, b'', []),
    'optional_view': (0, b'', []),
}


def written_images(check, verdicts, heap_cases=()):
    build, short, agree = check.build, check.short, check.agree
    for tier in ('dev', 'release'):
        tier_flags = ['--release'] if tier == 'release' else []
        for case, want in verdicts.items():
            made, r, artifact = build(case, tier)
            assert made.returncode == 0, (case, made.stderr)
            assert r['tier'] == tier and r['requested_roots'] == ['main'], r
            assert r['closure_complete'] and r['built'], r
            assert r['checked_entries'] == r['covered_checked_entries'] > 0, r
            assert r['generated_entries'] >= 1, r
            assert r['admitted_roots'] == ['main'] and not r['gaps'], r
            assert short(artifact) == want, (case, short(artifact), want)
            agree(fixture(case), artifact, tier_flags)
        for case in heap_cases:
            made, r, artifact = build(case, tier, heap=True)
            assert made.returncode == 0 and r['built'], (made, r)
            assert short(artifact) == verdicts[case]
            agree(fixture(case), artifact, [*tier_flags, '--internal-checked-heap'])


def computed_programs(check, section):
    """Programs whose every result Python worked out from the language's rules, not from a compiler.

    Each runs as development and release code, from both back ends. The first also runs with one operation changed,
    which must be refused: a check that accepts anything is no check."""
    for make in {**core_computed.SECTIONS, **core_programs.SECTIONS}[section]:
        program = make()
        root = check.out / 'computed' / program.name

        def built(name, source, flags, *, llvm=False):
            """Builds the program, or runs it if it is tests. Returns how to launch it."""
            path = root / name
            path.mkdir(parents=True)
            if program.files:
                target, main = path / 'package', path / 'package' / program.files[0][0]
            else:
                target = main = path / ('main.test.kova' if program.tests else 'main.kova')
            for file, text in ((main, source), *((target / name, text) for name, text in program.files[1:])):
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text(text)
            before = set(check.report.iterdir())
            if llvm:
                made = oracle(check.kova, path, target, check.env, flags=flags, tests=program.tests)
            else:
                made = run_kova([check.kova, 'test' if program.tests else 'build', *flags, target], cwd=path, env=check.env,
                                capture_output=True, timeout=60)
            # A note or warning, or a file the formatter rewrote, would mean the program isn't the one computed.
            assert main.read_text() == source, (program.name, name)
            if program.tests:
                return made
            products = [f'lib{program.name}.a', f'lib{program.name}.so', f'{program.name}.h'] if program.host else \
                [fixture_program(target) if program.files else 'main']
            assert outcome(made) == (0, ''.join(f'{file}\n' for file in products).encode(), b''), (program.name, name, made)
            if program.reached is not None and not llvm:
                record, = set(check.report.iterdir()) - before
                core_computed.verify_reached(program, [e['key'] for e in json.loads(record.read_bytes())['reached']])
            if not program.host:
                return path / products[0]
            (path / 'host.c').write_text(program.host)
            sanitize = ['-fsanitize=address'] if '--sanitize' in flags else []
            cc = run_command(['clang' if sanitize else 'cc', *sanitize, '-std=c11', '-Wall', '-Wextra', '-Werror', '-I.', 'host.c',
                              products[0], '-pthread', '-lm', '-o', 'host'], cwd=path, env=check.env, capture_output=True, timeout=30)
            assert outcome(cc) == (0, b'', b''), cc
            return path / 'host'

        def verify(artifact, tier, llvm=False):
            for launch in program.launches:
                if program.tests:
                    result = test_outcome(artifact)
                else:
                    result = outcome(run_command([artifact, *launch.args], cwd=artifact.parent, env=program_env(check.env),
                                                 input=launch.stdin, capture_output=True, timeout=30))
                core_computed.verify(program, launch, *result, tier=tier, llvm=llvm)

        for tier, flags in (('dev', []), ('release', ['--release'])):
            for flag in program.flags:
                verify(built(f'{tier}{flag[1:]}', program.source, [*flags, *filter(None, [flag])]), tier)
            verify(built(f'{tier}-llvm', program.source, [*flags, *filter(None, [flag])], llvm=True), tier, llvm=True)
        try:
            verify(built('faulty', program.faulty(), [*filter(None, [flag])]), 'dev')
        except core_computed.Refusal as refusal:
            print(f'core: computed {program.name}: a changed operation is refused ({str(refusal)[:200]})')
        else:
            raise AssertionError(f'{program.name}: the wrong program passed')
        print(core_casebook.computed_receipt(section, program), flush=True)


def program_env(env):
    """What a computed program sees: none of the compiler's settings, and sanitizers as their defaults have them."""
    return {k: v for k, v in env.items() if not k.startswith(('KOVA_', 'ASAN_', 'UBSAN_', 'LSAN_'))}


def scale(check):
    with core_casebook.expect('scale', core_casebook.scale_actions(check.kova, check.out)):
        scale_packages(check)
    core_casebook.scale_files(check.out)
    for receipt in core_casebook.scale_receipts():
        print(receipt, flush=True)


def scale_packages(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    short, agree, test_agreement = check.short, check.agree, check.test_agreement
    spec = importlib.util.spec_from_file_location('build_scale', ROOT / 'bench/build_scale/gen.py')
    gen = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(gen)

    for size in (10_000, 100_000):
        source = out / f'scale-{size}'
        gen.write_package(source, size, 964)
        core_casebook.scale_source(source, size)
        roots = len(list((source / 'src').glob('*.test.kova')))
        assert roots > 0
        path = out / f'dev-scale-{size}'
        path.mkdir()
        before = set(report.iterdir())
        made = run_kova([kova, 'build', str(source)], cwd=path, env=env, capture_output=True, timeout=60)
        r = core_casebook.scale_report(report, before, source, 'build')
        assert made.returncode == 0 and r['built'] and r['closure_complete'] and not r['gaps'], (made, r)
        ran = short(path / 'scale')
        assert ran[0] == 0 and ran[1].strip().isdigit() and not ran[2], ran
        before = set(report.iterdir())
        tested = run_kova([kova, 'test', str(source)], cwd=path, env=env, capture_output=True, timeout=180)
        r = core_casebook.scale_report(report, before, source, 'tests')
        assert tested.returncode == 0 and test_counts(tested.stdout, roots), (tested, r)
        assert r['test_executions'] == [True] * roots, r
        agree(source, path / 'scale', timeout=180)
        test_agreement(source, path.with_name(path.name + '-llvm-tests'), tested, timeout=180)
        print(f'core: scale {size}: score {ran[1].strip().decode()}, {roots} tests, agreed with LLVM')


ITERATION_CORPUS = ('native/native_iterator_read_capture', 'native/native_iterator_readonly_named_item',
                    'native/native_shape_mut_values_write', 'memory/dev_mixed_addressed_binding')


def iteration_book(check):
    return core_casebook.Iteration(check.kova, check.out, ROOT, ITERATION_CASES, ITERATION_OWNING,
                                   tuple(ITERATION_VERDICTS), ITERATION_TESTS, ITERATION_CORPUS)


def iteration(check):
    book = iteration_book(check)
    with core_casebook.expect('iteration', book.actions, book.observe):
        iteration_images(check)
    book.files()
    print(core_casebook.ITERATION_RECEIPT, flush=True)


def iteration_images(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    test_agreement = check.test_agreement
    iteration_cases(kova, out, env, report, test_agreement)
    written_images(check, ITERATION_VERDICTS, ('continuation', 'recursive_range', 'sort_capture', 'mixed_binding'))
    test_images(check, ITERATION_TESTS)
    # Corpus cases whose test images core covers whole, under the checking heap.
    for case in ITERATION_CORPUS:
        copy = out / ('corpus-' + case.replace('/', '-'))
        shutil.copytree(ROOT / 'tests/cases' / case, copy)
        before = set(report.iterdir())
        flags = [*([] if Path(case).name.startswith('dev_') else ['--release']), '--internal-checked-heap']
        tested = run_kova([kova, 'test', *flags, '.'], cwd=copy, env=env, capture_output=True, timeout=60)
        record, = set(report.iterdir()) - before
        r = json.loads(record.read_bytes())
        assert tested.returncode == 0 and all(r['test_executions']), (case, tested, r)
        test_agreement(copy, copy.with_name(copy.name + '-llvm'), tested, flags)


def workloads(check):
    book = core_casebook.Workloads(check.kova, check.out, ROOT)
    with core_casebook.expect('workloads', book.actions, book.observe):
        workload_images(check)
    book.files()
    print(core_casebook.WORKLOADS_RECEIPT, flush=True)


def workload_images(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    build, short, agree, llvm_build = check.build, check.short, check.agree, check.llvm_build
    test_agreement = check.test_agreement
    json_and_hello(kova, out, env, report, llvm_build, test_agreement)
    # The unchanged benchmark is one closed image with three independently checked inputs.
    text = out / 'text-source' / 'text_walks'
    shutil.copytree(ROOT / 'bench/text_walks/kova', text)
    made, row, native = build('text-walks', 'dev', heap=True, source=text)
    assert made.returncode == 0, (made, row)
    assert row['built'] and row['nonempty_roots'] == [True], row
    assert row['closure_complete'] and not row['gaps'], row
    assert row['checked_entries'] == row['covered_checked_entries'] > 0, row
    binaries = (native, llvm_build(text, native, ['--internal-checked-heap']))
    for variant in TEXT_WALKS:
        for artifact in binaries:
            ran = run_command([artifact, variant], cwd=artifact.parent, env=env, capture_output=True, timeout=120)
            assert (ran.returncode, ran.stderr) == (0, b'') and text_score(
                ran.stdout.decode(), variant) is not None, (artifact, variant, ran)
        print(f'core: text_walks/{variant}: native core and LLVM match the frozen checksum under the checking heap')
    loc_main(kova, out, env, report, llvm_build)
    lox = out / 'lox-test-source' / 'lox'
    shutil.copytree(ROOT / 'bench/lox/kova', lox)
    test_images(check, (*PROGRAM_TESTS, (lox, 8)))
    flags = ['--internal-checked-heap']
    for case in ('sieve', 'sort'):
        source = out / (case + '-source') / 'kova'
        shutil.copytree(ROOT / 'bench' / case / 'kova', source)
        path = out / f'dev-{case}'
        path.mkdir()
        before = set(report.iterdir())
        made = run_kova([kova, 'build', *flags, str(source)], cwd=path, env=env, capture_output=True, timeout=30)
        records = set(report.iterdir()) - before
        assert len(records) == 1, (case, made, records)
        record, = records
        r = json.loads(record.read_bytes())
        assert made.returncode == 0, (case, made.stderr.decode(), r)
        assert r['built'] and r['closure_complete'] and not r['gaps'], r
        # Time out the full workload generously: fast selection keeps most values on the stack.
        ran = short(path / case, timeout=120)
        assert ran == (0, bench_output(case), []), (case, ran)
        agree(source, path / case, flags, run_timeout=120)


def collection_section(check):
    book = core_casebook.Collections(check.kova, check.out, ROOT)
    with core_casebook.expect('collections', book.actions, book.observe):
        collection_images(check)
    book.files()
    print(core_casebook.COLLECTIONS_RECEIPT, flush=True)


def collection_images(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    build, execute, short, agree = check.build, check.execute, check.short, check.agree
    llvm_build, test_agreement = check.llvm_build, check.test_agreement
    collection_controls(kova, out, env, report, test_agreement)
    collections(kova, out, env, report, llvm_build, test_agreement)
    copied_view_address(kova, out, env, report)
    map_writable_lookup(kova, out, env, report, test_agreement)
    key_recipes(kova, out, env, report, execute)
    written_key_members(kova, out, env, report, llvm_build)
    key_temporaries(kova, out, env)
    made, r, artifact = build('map_views', 'dev', sanitize=True)
    assert made.returncode == 0 and r['built'], (made, r)
    assert short(artifact) == (0, b'', []), short(artifact)
    sanitized_map = agree(fixture('map_views'), artifact, ['--sanitize'])
    opaque_calls(sanitized_map.parent, 'memcmp', 'memmove', 'memset')
    made, r, artifact = build('map_views', 'dev', heap=True)
    assert made.returncode == 0 and r['built'], (made, r)
    assert short(artifact) == (0, b'', []), short(artifact)
    agree(fixture('map_views'), artifact, ['--internal-checked-heap'])


def c_calls(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    llvm_build = check.llvm_build
    c_program_export(kova, out, env, report)
    c_values(kova, out, env, report)
    shipped_c(kova, out, env, report)
    c_fault_site(kova, out, env, report)
    c_stack_boundaries(kova, out, env, report, llvm_build)
    c_link_output_name(kova, out, env, llvm_build)
    computed_programs(check, 'c-calls')


def c_hosts(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    build, short, llvm_build = check.build, check.short, check.llvm_build
    c_entry_host(kova, out, env, report, llvm_build)
    c_entry_host(kova, out, env, report, llvm_build, *C_HANDLES)
    c_entry_host(kova, out, env, report, llvm_build, *C_OVERALIGNED_HANDLES)
    c_library_threads(kova, out, env, report, llvm_build)
    c_checked_heap(kova, out, env, report, llvm_build)
    for tier in ('dev', 'release'):
        tier_flags = ['--release'] if tier == 'release' else []
        made, r, artifact = build('c_boundary', tier, tool_fixture=True)
        assert made.returncode == 0, (made.stderr, r)
        assert r['link'] == 'library', r
        assert r['built'] and r['closure_complete'] and r['generated_entries'] == 3, r
        assert r['checked_entries'] == r['covered_checked_entries'] == 3, r
        assert set(r['admitted_roots']) == {'boundary_call', 'boundary_count'}, r
        host_source = ROOT / 'tools/core_cases/c_boundary/host.c'
        backends = [artifact.parent, llvm_build(host_source.parent, artifact, tier_flags).parent]
        for build_dir in backends:
            for link in ('archive', 'shared'):
                host = build_dir / ('host-' + link)
                lib = ['./libboundary.a'] if link == 'archive' else ['-L.', '-lboundary', '-Wl,-rpath,$ORIGIN']
                cc = run_command(['cc', '-std=c11', '-Wall', '-Wextra', '-Werror', '-I.', str(host_source),
                                  *lib, '-pthread', '-lm', '-o', str(host)], cwd=build_dir,
                                 env=env, capture_output=True, timeout=20)
                assert cc.returncode == 0, cc.stderr
                ran = short(host)
                assert ran == (0, b'', []), (tier, link, ran)
    computed_programs(check, 'c-hosts')


def places(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    build, execute, agree, test_agreement = check.build, check.execute, check.agree, check.test_agreement
    result_view_layout(kova, out, env, report)
    borrowed_call_results(kova, out, env, report, test_agreement)
    narrowed_list_borrows(kova, out, env, report, test_agreement)
    addressed_outputs(kova, out, env, report, test_agreement)
    writable_places(kova, out, env, report)
    for flag, options in (('--internal-checked-heap', {'heap': True}), ('--sanitize', {'sanitize': True})):
        made, r, artifact = build('compound_indexed_store', 'dev', **options)
        assert made.returncode == 0 and r['built'], (made, r)
        ran = execute(artifact)
        assert outcome(ran) == (0, b'', b''), (flag, ran)
        assert r['closure_complete'] and r['checked_entries'] == r['covered_checked_entries'], r
        agree(ROOT / 'tests/cases/native/dev_core_compound_indexed_store', artifact, [flag])
    # An `in` formal returned directly as the success of a record result, one
    # bound to a local result first, and an inline array success indexed by
    # the caller. Each program asserts its own values.
    for case in ('record_success', 'bound_success'):
        for instrument, flag in (('heap', '--internal-checked-heap'), ('sanitize', '--sanitize')):
            made, r, artifact = build(case, 'dev', tool_fixture=True, **{instrument: True})
            assert made.returncode == 0 and r['closure_complete'], (case, made, r)
            assert outcome(execute(artifact)) == (0, b'', b''), (case, flag)
            agree(ROOT / 'tools/core_cases' / case, artifact, [flag])
    written_images(check, PLACE_VERDICTS)
    test_images(check, PLACE_TESTS)


def ownership_section(check):
    booked(check, core_casebook.Ownership(check.kova, check.out, ROOT, OWNERSHIP_TESTS), core_casebook.OWNERSHIP_RECEIPT, ownership)
    computed_programs(check, 'ownership')


def ownership(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    build, execute, agree, llvm_build = check.build, check.execute, check.agree, check.llvm_build
    test_agreement = check.test_agreement
    # An admitted image's final status is the command's: a link error reported once.
    for case, status, message, built in (
        ('route_link_error', 1, b'route_undefined_symbol', False),
        ('cleanup_unresolved', 134, b'panic: ran cleanup hook at src/main.kova:9:9', True),
    ):
        source = ROOT / 'tools/core_cases' / case
        before = set(report.iterdir())
        ran = run_kova([kova, 'run', '--internal-checked-heap', source], cwd=out, env=env, capture_output=True, timeout=60)
        record, = set(report.iterdir()) - before
        row = json.loads(record.read_bytes())
        assert (ran.returncode, ran.stdout) == (status, b'') and message in ran.stderr, ran
        assert row['built'] is built and not row['gaps'], row
        assert row['exit_status'] == (status if built else None), row

    partial_large_record(kova, out, env, report, test_agreement)
    source = fixture('cleanup_gap')
    made, r, artifact = build('cleanup_gap', 'dev', heap=True)
    assert made.returncode == 0, (made, r)
    assert r['closure_complete'] and not r['gaps'], r
    assert outcome(execute(artifact)) == (0, b'', b'')
    agree(source, artifact, ['--internal-checked-heap'])

    source = ROOT / 'tools/core_cases/cleanup_unresolved'
    for flag in ('--internal-checked-heap', '--sanitize'):
        made, row, artifact = build(source.name, 'dev', source=source,
                                    heap=flag == '--internal-checked-heap', sanitize=flag == '--sanitize')
        assert made.returncode == 0, (made, row)
        ran = execute(artifact)
        assert ran.returncode != 0 and b'panic: ran cleanup hook at src/main.kova:9:9' in ran.stderr, ran
        assert row['closure_complete'] and not row['unresolved'], row
        assert any(entry['key'].endswith('4:Part7:cleanup') for entry in row['reached']), row
        assert not row['gaps'], row
        agree(source, artifact, [flag])
    tagged_owners(kova, out, env, report, test_agreement, llvm_build, execute)
    lazy_temporaries(kova, out, env, report)
    for case in ('own_param_early_return', 'owner_entry_and_reentry', 'map_duplicate_key', 'set_duplicate_item'):
        source = ROOT / 'tools/core_cases' / case
        for flag in ('--internal-checked-heap', '--sanitize'):
            before = set(report.iterdir())
            ran = run_kova([kova, 'run', flag, source], cwd=out, env=env, capture_output=True, timeout=60)
            records = set(report.iterdir()) - before
            assert len(records) == 1, (case, flag, ran, records)
            r = json.loads(records.pop().read_bytes())
            assert r['built'], (ran, r)
            assert r['admitted_roots'] == ['main'] and r['nonempty_roots'] == [True], r
            assert outcome(ran) == (0, b'', b'') and r['exit_status'] == 0, (case, flag, ran, r)
            assert r['closure_complete'] and not r['gaps'], r
            llvm = out / f'{case}-{flag[2:]}-llvm'
            made = oracle(kova, llvm, source, env, flags=[flag])
            assert made.returncode == 0, (case, flag, made)
            emitted = execute(llvm / case)
            assert untraced(outcome(emitted)) == untraced(outcome(ran)), (case, flag, ran, emitted)
            print(f'core: {case} {flag}: core and LLVM agree')
    projected_take(kova, out, env, report, test_agreement)
    group_error_tests(kova, out, env, report, test_agreement)
    source = ROOT / 'tools/core_cases/owned_projection'
    for flag in ('--internal-checked-heap', '--sanitize'):
        ran = run_kova([kova, 'run', flag, source], cwd=out, env=env, capture_output=True, timeout=30)
        assert outcome(ran) == (0, b'', b''), (source, flag, ran)
    for flag, options in (('--internal-checked-heap', {'heap': True}), ('--sanitize', {'sanitize': True})):
        made, r, artifact = build('recursive_tree', 'dev', **options)
        assert made.returncode == 0, (made, r)
        ran = execute(artifact)
        assert (ran.returncode, ran.stdout) == (1, b'') and error_stderr(ran.stderr, b'f\n', 'dev'), (flag, ran)
        assert r['built'] and r['checked_entries'] == r['covered_checked_entries'], r
        assert {'cleanup:run', 'cleanup:push'} <= set(r['recipes']), r
        agree(fixture('recursive_tree'), artifact, [flag])
        print(f'core: recursive tree {flag}: {r["checked_entries"]} entries covered, exit {ran.returncode}')
    for flag, options in (('--internal-checked-heap', {'heap': True}), ('--sanitize', {'sanitize': True})):
        made, r, artifact = build('enum_cleanup', 'dev', **options)
        assert made.returncode == 0, (made, r)
        ran = execute(artifact)
        assert outcome(ran) == (0, b'', b''), (flag, ran)
        agree(fixture('enum_cleanup'), artifact, [flag])
    boxed_json_drop(kova, out, env, test_agreement)
    written_images(check, OWNERSHIP_VERDICTS, ('list_cleanup',))
    test_images(check, OWNERSHIP_TESTS)


def error_stderr(stderr, text, tier):
    if tier == 'release':
        return stderr == text
    message, marker, sites = stderr.partition(b'error trace:\n')
    return message == text and bool(marker and sites)


def entries(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    build, execute, llvm_build, test_agreement = check.build, check.execute, check.llvm_build, check.test_agreement
    root_entries(kova, out, env, report, test_agreement)
    written_test_image(kova, out, env, report, test_agreement)
    sanitized_test_roots(kova, out, env, report, test_agreement)
    for flag, options in (('--internal-checked-heap', {'heap': True}), ('--sanitize', {'sanitize': True})):
        made, r, artifact = build('return_try_unit', 'dev', **options)
        assert made.returncode == 0, (made, r)
        assert r['built'] and r['closure_complete'] and r['checked_entries'] == r['covered_checked_entries'], r
        for executable in (artifact, llvm_build(fixture('return_try_unit'), artifact, [flag])):
            ran = execute(executable)
            assert outcome(ran) == (0, b'unit success\n', b''), (executable, ran)
            with open('/dev/full', 'wb') as sink:
                ran = execute(executable, stdout=sink)
            assert (ran.returncode, ran.stdout) == (1, None) and error_stderr(
                ran.stderr, b'no space left on the device\n', 'dev'), (executable, ran)
        print(f'core: return try with unit success: {flag}, success and failure agree with LLVM')
    computed_programs(check, 'entries')


def io_traces(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    build, agree, test_agreement = check.build, check.agree, check.test_agreement
    file_and_clock(kova, out, env, report)
    hosted_traces(kova, out, env, report, test_agreement)
    task_panic_sites(kova, out, env, report)
    # Development traces: whole stderr of a written panic and of hosted test failures match their snapshots and LLVM's image.
    made, r, artifact = build('trace', 'dev')
    assert made.returncode == 0, (made, r)
    ran = run_command([artifact], cwd=artifact.parent, capture_output=True, timeout=15)
    agree(fixture('trace'), artifact)
    assert outcome(ran) == (-signal.SIGABRT, b'', core_casebook.panics(fixture('trace'), 'dev')[0]), ran
    for case in ('native/scalar_trace', 'native/scalar_expect'):
        copy = out / ('trace-' + case.replace('/', '-'))
        shutil.copytree(ROOT / 'tests/cases' / case, copy)
        tested = run_kova([kova, 'test', '--internal-checked-heap', '.'], cwd=copy, env=env, capture_output=True, timeout=60)
        test_agreement(copy, copy.with_name(copy.name + '-llvm'), tested, ['--internal-checked-heap'])
        stdout, _, status = (copy / 'expected.txt').read_bytes().split(b'\ntest: dev\n')[1].partition(b'exit: ')
        assert b'  in ' in stdout and test_outcome(tested) == (int(status.split()[0]), comparable_test_output(stdout), b''), (case, tested)
    computed_programs(check, 'io-traces')


def layout(check):
    kova, out, env, build = check.kova, check.out, check.env, check.build
    execute, short, agree = check.execute, check.short, check.agree
    # Large reads and initialized bindings must fit an ordinary thread stack.
    # Check execution, not the number or placement of the compiler's copies.
    for source, tier, limit_mib in (
        (ROOT / 'tests/cases/memory/dev_array_init_stack', 'dev', 8),
        (ROOT / 'tools/core_cases/large_value_bindings', 'dev', 10),
        (ROOT / 'tools/core_cases/large_value_bindings', 'release', 8),
    ):
        made, row, artifact = build(source.name, tier, heap=True, source=source)
        assert made.returncode == 0, (made, row)
        limit = limit_mib * 1024 * 1024
        ran = run_command(['prlimit', f'--stack={limit}:{limit}', '--', artifact],
                          cwd=artifact.parent, capture_output=True, timeout=15)
        assert outcome(ran) == (0, b'', b''), (source.name, tier, ran)

    # Size alone must never change admission or the result of a written main.
    for source in (large_body(out), *(ROOT / 'tools/core_cases' / name
                                    for name in ('wide_record', 'large_array', 'many_arguments', 'many_arguments_mixed'))):
        for instrument, flag in (('heap', '--internal-checked-heap'), ('sanitize', '--sanitize')):
            made, r, artifact = build(source.name, 'dev', source=source, **{instrument: True})
            assert made.returncode == 0, (made, r)
            ran = execute(artifact)
            assert outcome(ran) == (0, b'', b''), ran
            agree(source, artifact, [flag])

    # Objects and frames past the x86-64 frame encoding (disp32) never reach a
    # narrowing cast. One object that cannot fit has no layout; a frame whose
    # slots add up past it is found only once the body is built. Both are the
    # target's limit, reported as the user's error: not a cast failure, wrong
    # offsets or an internal error.
    for name, limit in (('wide_layout', b'`big` has a value of more than 2 GiB'),
                        ('wide_frame', b'`big` needs a stack frame of more than 2 GiB')):
        source = ROOT / 'tools/core_cases' / name
        path = out / ('wide-' + name)
        path.mkdir()
        made = run_kova([kova, 'build', str(source)], cwd=path, env=env, capture_output=True, timeout=120)
        assert made.returncode == 1 and not (path / fixture_program(source)).exists(), (name, made)
        assert b'error[target-limit]: ' + limit in made.stderr, (name, made)
    # More live outgoing operands than there are non-fixed GPR homes.
    # Check word order and call-preserved values with real calls in the operands.
    for tier in ('dev', 'release'):
        for instrument in ('heap', 'sanitize'):
            flags = ['--release'] if tier == 'release' else []
            flags.append('--internal-checked-heap' if instrument == 'heap' else '--sanitize')
            made, r, artifact = build('call_pressure', tier, **{instrument: True})
            assert made.returncode == 0, (made, r)
            assert outcome(execute(artifact)) == (0, b'', b''), (tier, instrument)
            agree(fixture('call_pressure'), artifact, flags)
    # A later operand mutates the first operand's source, through a raw
    # pointer. Both direct and scoped calls must see the eager snapshot.
    for instrument, flag in (('heap', '--internal-checked-heap'), ('sanitize', '--sanitize')):
        made, r, artifact = build('object_arguments', 'dev', tool_fixture=True, **{instrument: True})
        assert made.returncode == 0, (made, r)
        ran = execute(artifact)
        assert outcome(ran) == (0, b'', b''), ran
        agree(ROOT / 'tools/core_cases/object_arguments', artifact, [flag])
    made, r, artifact = build('scale_parts', 'dev', heap=True)
    assert made.returncode == 0 and r['built'], (made, r)
    assert short(artifact) == (0, b'', []), short(artifact)
    agree(fixture('scale_parts'), artifact, ['--internal-checked-heap'])


def booked(check, book, receipt, images):
    """Run a section's images against its casebook's exact commands, results, reports and files."""
    with core_casebook.expect(book.section, book.actions, book.observe):
        images(check)
    book.files()
    print(receipt, flush=True)


def numeric_section(check):
    booked(check, core_casebook.Numeric(check.kova, check.out, ROOT, NUMERIC_TESTS), core_casebook.NUMERIC_RECEIPT, numeric_images)
    computed_programs(check, 'numeric')


def places_book(check):
    return core_casebook.Places(check.kova, check.out, ROOT, PLACE_TESTS, [ROOT / case for case, _ in BORROWED_CALL_RESULTS])


def places_section(check):
    booked(check, places_book(check), core_casebook.PLACES_RECEIPT, places)
    computed_programs(check, 'places')


def scalar_section(check):
    booked(check, core_casebook.Scalar(check.kova, check.out, ROOT), core_casebook.SCALAR_RECEIPT, scalar_images)
    computed_programs(check, 'scalar')


def layout_section(check):
    booked(check, core_casebook.Layout(check.kova, check.out, ROOT), core_casebook.LAYOUT_RECEIPT, layout)
    computed_programs(check, 'layout')


def numeric_images(check):
    kova, out, env, build = check.kova, check.out, check.env, check.build
    short, agree, test_agreement = check.short, check.agree, check.test_agreement
    numeric(kova, out, env, build, short, agree, test_agreement)
    test_images(check, NUMERIC_TESTS)


def asan_lifetimes(check):
    kova, out, env, execute = check.kova, check.out, check.env, check.execute
    lifetimes(kova, out, env, execute)
    computed_programs(check, 'asan-lifetimes')


TEXT_TESTS = (('tests/cases/control-flow/match_string_lengths', 3),)


def text_images(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    byte_text(kova, out, env, report)
    test_images(check, TEXT_TESTS)
    computed_programs(check, 'text')


def bulk_memory(check):
    source = ROOT / 'tools/core_cases/large_array'
    for flags in (['--sanitize'], []):
        path = check.out / ('asan' if flags else 'plain')
        made = oracle(check.kova, path, source, check.env, flags=flags)
        assert made.returncode == 0, made
        if flags:
            opaque_calls(path, 'memmove', 'memset')
        else:
            ir = (path / IR_NAME).read_text()
            for name, suffix in (('memmove', 'p0.p0.i64'), ('memset', 'p0.i64')):
                assert f'call void @llvm.{name}.{suffix}(' in ir, f'expected a fixed-size {name} intrinsic'
        assert outcome(check.execute(path / fixture_program(source))) == (0, b'', b'')
    computed_programs(check, 'bulk-memory')


def scalar_images(check):
    kova, out, env = check.kova, check.out, check.env
    # The spill report describes allocator traffic.
    path = out / 'spills'
    path.mkdir()
    raw = path / 'spills.jsonl'
    made = run_kova([kova, 'build', f'--internal-spills={raw}', ROOT / 'tests/cases/native/dev_core_scalar'],
                       cwd=path, env=env, capture_output=True, timeout=30)
    assert made.returncode == 0, made
    rows = [json.loads(line) for line in raw.read_bytes().splitlines()]
    assert len(rows) > 1 and rows[-1] is None, rows
    assert any(r['body']['edits'] for r in rows[:-1]), rows
    written_images(check, SCALAR_VERDICTS)


def discovery(check):
    kova, out, env, report = check.kova, check.out, check.env, check.report
    execute, llvm_build = check.execute, check.llvm_build
    discovery_callable_targets(kova, out, env, report)
    discovery_clone(kova, out, env, report)
    discovery_owned_operands(kova, out, env, report, llvm_build, execute)
    discovery_witness(kova, out, env, report)
    computed_programs(check, 'discovery')


def boxed_json_drop(kova, out, env, test_agreement):
    flag = '--internal-checked-heap'
    report = Path(env['KOVA_INTERNAL_BACKEND_REPORT'])
    for tier in ('dev', 'release'):
        flags = [flag, *(['--release'] if tier == 'release' else [])]
        copy = out / f'json-drop-{tier}'
        shutil.copytree(ROOT / 'tests/cases/encoding/boxed_json_drop', copy)
        before = set(report.iterdir())
        tested = run_kova([kova, 'test', *flags, '.'], cwd=copy, env=env, capture_output=True, timeout=60)
        record, = set(report.iterdir()) - before
        r = json.loads(record.read_bytes())
        assert tested.returncode == 0 and not tested.stderr, (flags, tested, r)
        assert test_counts(tested.stdout, 1), tested
        assert r['test_executions'] == [True] and r['checked_entries'] == r['covered_checked_entries'], r
        test_agreement(copy, copy.with_name(copy.name + '-llvm'), tested, flags)
        print(f'core: boxed JSON {tier}: {r["checked_entries"]} entries covered, one test executed')


def root_entries(kova, out, env, report, test_agreement):
    effects = ROOT / 'tests/cases/effects'
    startup = 'dev_core_startup_args'
    owned = 'dev_core_main_owned_error'
    literal = 'dev_core_main_error_literal'
    hosted = 'dev_core_io_test_root'
    gaps = []
    for tier in ('dev', 'release'):
        for heap in (False, True):
            flags = [*(['--release'] if tier == 'release' else []),
                     *(['--internal-checked-heap'] if heap else [])]
            for case, full in ((startup, False), (startup, True), (owned, False), (literal, False), (hosted, False)):
                action = 'test' if case == hosted else 'run'
                wanted = ['real Io returns', 'failed try reports the error'] if case == hosted else ['main']
                path = out / f'{case}-{tier}-{heap}-{full}'
                shutil.copytree(effects / case, path)
                args = ['a b', ''] if case == startup else ['/no/such/file'] if case == literal else []

                def launch(command, options=env, executable=None):
                    with (open('/dev/full', 'wb') if full else nullcontext(subprocess.PIPE)) as sink:
                        return run_command(command, cwd=path, env=options, executable=executable,
                                           stdout=sink, stderr=subprocess.PIPE, timeout=60)

                before = set(report.iterdir())
                target = source_target(path)
                ran = launch([kova, action, *flags, target.relative_to(path), *(['--', *args] if args else [])])
                record, = set(report.iterdir()) - before
                r = json.loads(record.read_bytes())
                assert r['tier'] == tier and set(r['runtime']) == {('checked_heap' if heap else 'plain')}, r
                assert r['requested_roots'] == wanted, r
                if r['gaps']:
                    gaps.append((case, tier, heap, r['covered_checked_entries'], r['checked_entries'], r['gaps']))
                    continue
                assert r['built'] and r['closure_complete'] and r['admitted_roots'] == wanted, r
                assert r['covered_checked_entries'] == r['checked_entries'] > 0, r
                assert r['exit_status'] == ran.returncode, r
                if action == 'test':
                    assert r['test_executions'] == [True, False], r  # Both ran; the second must fail.
                    test_agreement(path, path.with_name(path.name + '-llvm'), ran, flags)
                else:
                    llvm = path.with_name(path.name + '-llvm')
                    made = oracle(kova, llvm, path, env, flags=flags)
                    assert made.returncode == 0, (case, made)
                    name = fixture_program(path)
                    assert untraced(outcome(launch([name, *args], executable=llvm / name))) == untraced(outcome(ran)), (case, ran)
                print(f'core: {case}: {tier} {next(iter(r["runtime"]))}, '
                      f'{r["covered_checked_entries"]}/{r["checked_entries"]} entries, {len(wanted)} root(s) ran')
                if full:
                    assert (ran.returncode, ran.stdout) == (1, None) and error_stderr(
                        ran.stderr, b'no space left on the device\n', tier), ran
                elif case == startup:
                    assert outcome(ran) == (7, b'argv and Io\n', b''), ran
                elif case == owned:
                    assert (ran.returncode, ran.stdout) == (1, b'') and error_stderr(
                        ran.stderr, b'main returned an owned error\n', tier), ran
                    if tier == 'dev' and heap:
                        main_error_stderr(kova, path, env, flags)
                elif case == literal:
                    # No `format` of its own: the literal form, payload included; the owned path is dropped.
                    assert (ran.returncode, ran.stdout) == (1, b'') and error_stderr(
                        ran.stderr, b'MainError.Open{ path: "/no/such/file", cause: Cause.Denied, tries: 3 }\n', tier), ran
                else:
                    snapshot, status = (path / 'expected.txt').read_bytes().rsplit(b'exit: ', 1)
                    assert test_outcome(ran) == (int(status), dev_test_snapshot(snapshot, tier), b''), ran
    assert not gaps, gaps


def written_test_image(kova, out, env, report, test_agreement):
    """A test closure reaching `process::executable` plans one written image for every root."""
    effects = ROOT / 'tests/cases/effects'
    mixed = ['real Io sees its own file', 'a root with no capability', 'a simulated root gets its own world',
             'a failed try reports its error', 'an expected panic', 'an unexpected panic names its test']
    # Each snapshot's first block is the tier its case runs in.
    for case, roots, verdicts, tier in (
        ('dev_core_written_test_image', mixed, ['pass', 'pass', 'pass', 'fail', 'expected_panic', 'fail'], 'dev'),
        ('process_self', ['pid', 'executable', 'env::all', 'is_tty'], ['pass'] * 4, 'release'),
    ):
        snapshot, status = (effects / case / 'expected.txt').read_bytes().split(b'\n\n', 1)[0].rsplit(b'exit: ', 1)
        flags = ['--internal-checked-heap', '--seed=7', *(['--release'] if tier == 'release' else [])]
        path = out / f'written-{case}-{tier}'
        shutil.copytree(effects / case, path)
        before = set(report.iterdir())
        ran = run_kova([kova, 'test', *flags, '.'], cwd=path, capture_output=True,
                          env=dict(env, TMPDIR=str(path)), timeout=60)
        record, = set(report.iterdir()) - before
        r = json.loads(record.read_bytes())
        assert r['link'] == 'written' and r['target'] == 'x86_64_linux_musl', (ran, r)
        assert r['tier'] == tier and r['requested_roots'] == roots and r['root_results'] == verdicts, r
        assert test_outcome(ran) == (int(status), comparable_test_output(snapshot), b''), (case, tier, ran)
        assert r['built'] and r['closure_complete'] and not r['gaps'] and r['admitted_roots'] == roots, r
        test_agreement(path, path.with_name(path.name + '-llvm'), ran, flags)
        print(f'core: {case} {tier}: {len(roots)} roots ran from one written test image')


def narrowed_list_borrows(kova, out, env, report, test_agreement):
    for name in ('borrows', 'narrowed_list_borrows'):
        source = ROOT / 'tests/cases/memory' / name
        snapshot, status = (source / 'expected.txt').read_bytes().rsplit(b'exit: ', 1)
        expected = (int(status), snapshot, b'')
        roots = summary(snapshot).passed
        case = out / name
        shutil.copytree(source, case)
        for flag in ('--internal-checked-heap', '--sanitize'):
            flags = ['--release', flag]
            before = set(report.iterdir())
            tested = run_kova([kova, 'test', *flags, '.'], cwd=case, env=env, capture_output=True, timeout=60)
            assert outcome(tested) == expected, (flag, tested)
            record, = set(report.iterdir()) - before
            receipt = json.loads(record.read_bytes())
            assert receipt['root_results'] == ['pass'] * roots, receipt
            test_agreement(case, out / f'{name}-llvm-{flag[2:]}', tested, flags)
            print(f'core: {name} {flag}: {roots} roots passed on core and LLVM')


def map_writable_lookup(kova, out, env, report, test_agreement):
    """`Map->get` hands out the stored entry's place: the unchanged merge case,
    and lookups after the entry list and table have been reallocated."""
    merge = ROOT / 'tests/cases/native/native_shape_entries_optmut_get_merge'
    snapshot, status = (merge / 'expected.txt').read_bytes().rsplit(b'exit: ', 1)
    for source, expected, roots in ((merge, (int(status), snapshot, b''), 1),
                                    (ROOT / 'tools/core_cases/map_lookup_backing', None, 2)):
        for flag in ('--internal-checked-heap', '--sanitize'):
            path = out / f'{source.name}-{flag[2:]}'
            shutil.copytree(source, path)
            flags = ['--release', flag]
            before = set(report.iterdir())
            ran = run_kova([kova, 'test', *flags, '.'], cwd=path, env=env, capture_output=True, timeout=60)
            record, = set(report.iterdir()) - before
            receipt = json.loads(record.read_bytes())
            assert receipt['root_results'] == ['pass'] * roots, (ran, receipt)
            assert expected is None or outcome(ran) == expected, (ran, expected)
            assert not ran.stderr, ran
            assert receipt['closure_complete'] and not receipt['gaps'], receipt
            test_agreement(path, path.with_name(path.name + '-llvm'), ran, flags)
            print(f'core: {source.name} {flag}: {receipt["covered_checked_entries"]} entries covered, executed')


def sanitized_test_roots(kova, out, env, report, test_agreement):
    cases = ROOT / 'tests/cases'
    panic = 'negative integers cannot become unsigned'
    fixtures = (
        ('effects/dev_core_io_test_root', ['real Io returns', 'failed try reports the error'], ['pass', 'fail'], []),
        ('effects/dev_core_sim_test_root', ['the runner lends a fresh world', 'the second root has its own world',
                                          'a mixed runner also calls roots without a world'], ['pass'] * 3, []),
        ('c-abi/c_sources_std', ["a source takes the C compiler's default standard"], ['pass'], []),
        ('c-abi/c_test_constructor_export', ['the C constructor calls an export before the test starts'], ['pass'], []),
        ('strings/dev_core_byte_text', ['byte ranges, text construction and borrows'], ['pass'], []),
        ('native/dev_core_numeric', [panic], ['expected_panic'], [f'--internal-test={panic}']),
    )
    for tier in ('dev', 'release'):
        for case, roots, verdicts, extra in fixtures:
            source = out / f'asan-tests-{Path(case).name}-{tier}'
            shutil.copytree(cases / case, source)
            flags = ['--sanitize', *(['--release'] if tier == 'release' else []), *extra]
            if not extra:
                snapshot = (source / 'expected.txt').read_bytes().split(b'\n\n', 1)[0].rstrip()
                text, code = snapshot.rsplit(b'exit: ', 1)
                expected = (int(code), dev_test_snapshot(text, tier), b'')
            before = set(report.iterdir())
            ran = run_kova([kova, 'test', *flags, '.'], cwd=source, env=env, capture_output=True, timeout=60)
            receipt, = set(report.iterdir()) - before
            r = json.loads(receipt.read_bytes())
            assert r['link'] == 'system' and r['tier'] == tier, (ran, r)
            assert r['runtime'] == {'sanitized': 'address'} and r['requested_roots'] == roots, r
            assert r['admitted_roots'] == roots and all(r['nonempty_roots']) and r['root_results'] == verdicts, r
            if extra:
                selected_pass(ran, source, 'numeric', panic)
            else:
                assert test_outcome(ran) == expected, (ran, expected)
            if case == 'c-abi/c_test_constructor_export':
                assert r['generated_entries'] == 2, r  # The test adapter and the C export adapter.
            assert r['built'] and r['closure_complete'] and not r['gaps'] and r['exit_status'] == ran.returncode, r
            test_agreement(source, source.with_name(source.name + '-llvm'), ran, flags)
            print(f'core: {case}: {tier} ASan via system link, {len(roots)} root(s) ran with expected verdicts')


def main_error_stderr(kova, source, env, flags):
    # An uncaught main error is a runtime diagnostic, not a program stream
    # write: an undrained nonblocking stderr must not prevent shutdown.
    path = source.with_name(source.name + '-stderr')
    path.mkdir()
    made = run_kova([kova, 'build', *flags, source], cwd=path, env=env, capture_output=True, timeout=60)
    assert made.returncode == 0, made
    reader, writer = os.pipe2(os.O_NONBLOCK)
    try:
        chunk = b'x' * os.fpathconf(writer, 'PC_PIPE_BUF')
        try:
            while True:
                os.write(writer, chunk)
        except BlockingIOError:
            pass
        ran = run_command([path / fixture_program(source)], cwd=path, stderr=writer, timeout=30)
        assert ran.returncode == 1, ran
    finally:
        os.close(writer)
        os.close(reader)


def numeric(kova, out, env, build, short, agree, test_agreement):
    source = ROOT / 'tests/cases/native/dev_core_numeric'
    copy = out / 'numeric-tests'
    shutil.copytree(source, copy)
    report = Path(env['KOVA_INTERNAL_BACKEND_REPORT'])
    before = set(report.iterdir())
    tested = run_kova([kova, 'test', '--internal-checked-heap', '.'], cwd=copy, env=env, capture_output=True, timeout=60)
    records = set(report.iterdir()) - before
    assert len(records) == 1, tested
    record, = records
    r = json.loads(record.read_bytes())
    assert tested.returncode == 0, (tested, r)
    assert test_counts(tested.stdout, 6), tested
    assert r['test_executions'] == [True] * 6, r
    test_agreement(copy, copy.with_name(copy.name + '-llvm'), tested, ['--internal-checked-heap'])
    for case, fault in (('numeric_bad_conversion', b'conversion out of range at main.kova:2:12'),
                        ('numeric_bad_division', b'integer overflow at main.kova:2:17')):
        made, r, artifact = build(case, 'dev', heap=True)
        assert made.returncode == 0, (made, r)
        code, stdout, stderr = short(artifact)
        assert (code, stdout, stderr) == (-signal.SIGABRT, b'', [b'panic: ' + fault]), (case, stderr)
        agree(source.with_name('dev_core_' + case), artifact, ['--internal-checked-heap'])


def lifetimes(kova, out, env, execute):
    scalar = '''\n    var word: u64 = 42\n    c::save_word(ptr::of(mut word))\n'''
    # A declaration adopts the call's fresh result home as its cell: that slot
    # is live while the callee writes it and ends at the binding's scope exit.
    adopted = '''\n    var words: [4]u64 = filled_words()\n    c::save_word(ptr::of(mut words[3]))\n'''
    helper = 'fn filled_words() [4]u64 {\n    return [4]u64.filled(42)\n}\n\n'
    native = '''\n    let p = c::saved_word()\n    if p == null {\n        panic("C saved a null pointer")\n    }\n    if ptr::read(ptr::add(p, 0)) != 42 {\n        panic("wrong word")\n    }\n'''
    foreign = '''\n    if c::read_word() != 42 {\n        panic("wrong word")\n    }\n'''
    # `loop`: each pass's binding begins storage again; reading it in the pass stays silent.
    for form, saves, extent in (*(('scalar', scalar, e) for e in ('live', 'loop', 'scope', 'return')),
                                ('adopted', adopted, 'loop'), ('adopted', adopted, 'scope')):
        for name, read in (('native', native), ('c', foreign)):
            root = out / f'asan-{form}-{extent}-{name}'
            source = root / 'input'
            shutil.copytree(ROOT / 'tools/core_cases/asan_lifetime', source)
            (source / 'kova.toml').write_text('name = "word"\nversion = "0.1.0"\n[c]\nsources = ["word.c"]\n')
            (source / 'src').mkdir()
            if extent == 'loop':
                body = '#c(never_blocks)\nfn main() {\n    for _ in 0..<3 {' + saves + read + '    }\n}\n'
            elif extent == 'return':
                body = '#c(never_blocks)\nfn save() {' + saves + '}\n#c(never_blocks)\nfn main() {\n    save()\n' + read + '}\n'
            else:
                body = '#c(never_blocks)\nfn main() {\n    if true {' + saves
                body += (read + '    }\n' if extent == 'live' else '    }\n' + read) + '}\n'
            (source / 'src/main.kova').write_text('import c\nimport std::ptr\n\n' + (helper if form == 'adopted' else '') + body)
            opt = dict(env, ASAN_OPTIONS='detect_stack_use_after_return=1')
            made = run_kova([kova, 'build', '--sanitize', str(source)], cwd=root, env=opt,
                               capture_output=True, timeout=60)
            assert made.returncode == 0, (form, extent, name, made)
            llvm = root / 'llvm'
            built = oracle(kova, llvm, source, opt, flags=['--sanitize'])
            assert built.returncode == 0, (form, extent, name, built)
            runs = (execute(root / 'word', opt), execute(llvm / 'word', opt))
            if extent in ('live', 'loop'):
                assert all(outcome(ran) == (0, b'', b'') for ran in runs), (form, extent, name, runs)
            else:
                want = b'use-after-poison' if extent == 'scope' else b'stack-use-after-return'
                # Native code addresses and the ASan stack trace differ; the
                # first fault's class, access, output and exit status must not.
                assert runs[0].returncode == runs[1].returncode != 0, (form, extent, name, runs)
                for ran in runs:
                    fault = re.search(rb'ERROR: AddressSanitizer: ([a-z-]+) on address [^\n]+\n'
                                      rb'((?:READ|WRITE) of size \d+) at ', ran.stderr)
                    assert not ran.stdout and fault and fault.groups() == (want, b'READ of size 8'), (form, extent, name, ran)


def c_link_output_name(kova, out, env, llvm_build):
    source = ROOT / 'tools/core_cases/c_link_name/kova-code.o.kova'
    path = out / 'c-link-name'
    path.mkdir()
    flags = ['--sanitize']
    ran = run_kova([kova, 'run', *flags, source, '--', 'a b'], cwd=path, env=env, capture_output=True, timeout=60)
    assert outcome(ran) == (7, b'', b''), ran
    made = run_kova([kova, 'build', *flags, source], cwd=path, env=env, capture_output=True, timeout=60)
    assert outcome(made) == (0, b'kova-code.o\n', b''), made
    artifact = path / 'kova-code.o'
    for program in (artifact, llvm_build(source, artifact, flags)):
        ran = run_command([program, 'a b'], cwd=program.parent, env=env, capture_output=True, timeout=15)
        assert outcome(ran) == (7, b'', b''), ran


def c_checked_heap(kova, out, env, report, llvm_build):
    """A C-linked main and a C host must actually execute checked-heap artifacts."""
    fixtures = ROOT / 'tools/core_cases'
    # The C call section also compiles this fixture in development mode.
    main = out / 'source' / 'c_stack_args'
    shutil.copytree(fixtures / main.name, main)
    library = fixtures / 'c_heap_owner'
    failures = []
    for tier in ('dev', 'release'):
        flags = [*(['--release'] if tier == 'release' else []), '--internal-checked-heap']

        def invoke(source, action, link):
            path = out / f'c-heap-{source.name}-{tier}-{action}'
            path.mkdir()
            before = set(report.iterdir())
            made = run_kova([kova, action, *flags, str(source)], cwd=path, env=env, capture_output=True, timeout=60)
            if made.returncode != 0:
                failures.append((path.name, made.stderr.decode(errors='replace')))
                return path, None
            receipt, = set(report.iterdir()) - before
            row = json.loads(receipt.read_bytes())
            assert row['built'] and row['tier'] == tier, row
            assert set(row['runtime']) == {'checked_heap'} and row['link'] == link, row
            assert row['target'] == 'x86_64_linux_gnu', row
            assert row['exit_status'] == (0 if action == 'run' else None), row
            assert row['closure_complete'] and not row['gaps'], row
            if action == 'run':
                assert outcome(made) == (0, b'', b''), made
            return path, row

        path, row = invoke(main, 'build', 'system')
        if row:
            assert row['admitted_roots'] == ['main'] and row['nonempty_roots'] == [True], row
            artifact = path / main.name
            for program in (artifact, llvm_build(main, artifact, flags)):
                ran = run_command([program], cwd=program.parent, env=env, capture_output=True, timeout=15)
                assert outcome(ran) == (0, b'', b''), ran
            print(f'core: checking heap {tier}: executed written C-linked main')
        _, row = invoke(main, 'run', 'system')
        if row:
            assert row['admitted_roots'] == ['main'] and row['nonempty_roots'] == [True], row
            print(f'core: checking heap {tier}: executed C-linked main through run')

        path, row = invoke(library, 'build', 'library')
        if row:
            assert set(row['admitted_roots']) == {'heap_owner_call', 'heap_owner_drop_log'}, row
            assert row['nonempty_roots'] == [True, True], row
            for directory in (path, llvm_build(library, path / 'libheap_owner.a', flags).parent):
                for link in ('archive', 'shared'):
                    lib = ['./libheap_owner.a'] if link == 'archive' else ['-L.', '-lheap_owner', '-Wl,-rpath,$ORIGIN']
                    host = directory / ('host-' + link)
                    cc = run_command(['clang', '-std=c11', '-Wall', '-Wextra', '-Werror', '-I.',
                                      str(library / 'host.c'), *lib, '-pthread', '-lm', '-o', host],
                                     cwd=directory, env=env, capture_output=True, timeout=30)
                    assert cc.returncode == 0, cc
                    ran = run_command([host], cwd=directory, env=env, capture_output=True, timeout=15)
                    assert outcome(ran) == (0, b'', b''), ran
                    if directory == path:
                        print(f'core: checking heap {tier}: executed C host ({link})')
    assert not failures, '\n'.join(f'{action}: {error}' for action, error in failures)


def written_key_members(kova, out, env, report, llvm_build):
    source = ROOT / 'tools/core_cases/written_key_members'
    flags = ['--internal-checked-heap']
    before = set(report.iterdir())
    ran = run_kova([kova, 'run', *flags, source], cwd=out, env=env, capture_output=True, timeout=30)
    record, = set(report.iterdir()) - before
    row = json.loads(record.read_bytes())
    assert outcome(ran) == (0, b'', b''), (ran, row)
    assert row['closure_complete'] and not row['unresolved'] and not row['gaps'], row
    assert row['covered_checked_entries'] == row['checked_entries'] > 0, row
    entries = {entry['key'] for entry in row['reached'] if entry['covered']}
    assert all(any(k.endswith(suffix) for k in entries) for suffix in (equality_entry_suffix('Inner'), 'Inner4:hash')), row
    path = out / source.name
    path.mkdir()
    binary = llvm_build(source, path / fixture_program(source), flags)
    assert outcome(run_command([binary], cwd=binary.parent, env=env, capture_output=True, timeout=30)) == (0, b'', b'')


def key_temporaries(kova, out, env):
    source = ROOT / 'tests/cases/expressions/dev_core_key_temporaries'
    for flag in ('--internal-checked-heap', '--sanitize'):
        path = out / f'key-temporaries-{flag[2:]}'
        path.mkdir()
        ran = run_kova([kova, 'run', flag, source], cwd=path, capture_output=True, env=env, timeout=60)
        assert outcome(ran) == (0, b'', b''), (flag, ran)
    fixture = out / 'key_projections'
    shutil.copytree(ROOT / 'tools/core_cases' / fixture.name, fixture)
    for flag in ('--internal-checked-heap', '--sanitize'):
        ran = run_kova([kova, 'test', '--release', flag, '.'], cwd=fixture, capture_output=True, env=env, timeout=60)
        assert ran.returncode == 0 and test_counts(ran.stdout, 1), (flag, ran)


def key_recipes(kova, out, env, report, execute):
    """Compare values/verdicts, not the hashes of separately seeded processes."""
    fixtures = ('expressions/dev_core_key_recipes', 'control-flow/dev_core_match_string')
    for case, roots in (*zip(fixtures, (1, 2)), ('set', 0)):
        path = out / Path(case).name
        before = set(report.iterdir())
        if roots:
            shutil.copytree(ROOT / 'tests/cases' / case, path)
            ran = run_kova([kova, 'test', '--internal-checked-heap', '.'], cwd=path, env=env, capture_output=True, timeout=60)
            assert not ran.stderr, ran
        else:
            path.mkdir()
            source = ROOT / 'bench/set/kova'
            made = run_kova([kova, 'build', '--internal-checked-heap', str(source)],
                               cwd=path, env=env, capture_output=True, timeout=60)
            assert made.returncode == 0, made
            ran = execute(path / 'set', env=env, timeout=60)
            assert outcome(ran) == (0, b'', b''), ran
        record, = set(report.iterdir()) - before
        r = json.loads(record.read_bytes())
        assert ran.returncode == 0, (ran, r)
        assert r['built'] and r['closure_complete'] and r['checked_entries'] == r['covered_checked_entries'], r
        if roots:
            assert r['test_executions'] == [True] * roots, r
        print(f'core: {case}: {r["checked_entries"]} checked entries covered, '
              f'{r["generated_entries"]} generated entries, {roots or 1} observations')


def c_stack_boundaries(kova, out, env, report, llvm_build):
    """Clang callees and hosts check the actual scalar ABI."""
    cases = (('c_pointer', 'pointer'), ('c_varargs', 'c_varargs'), ('c_record_results', 'c_record_results'),
             ('c_record_classes', 'c_record_classes'), ('c_stack_args', 'c_stack_args'),
             ('c_null_pointer', 'c_null_pointer'), ('c_record_args', 'c_record_args'),
             ('c_record_splits', 'c_record_splits'), ('c_record_args16', 'c_record_args16'),
             ('c_mixed_args', 'c_mixed_args'), ('c_record_align16', 'c_record_align16'),
             ('c_record_overaligned', 'c_record_overaligned'), ('c_record_entries', 'c_record_entries'),
             ('c_record_realigned_entries', 'c_record_realigned_entries'), ('c_record_x87', 'c_record_x87'),
             ('c_stack_entries', 'libc_stack_entries.a'))
    failures = []
    for flag, fixtures in (('--sanitize', cases), ('--internal-checked-heap', cases[-10:])):
        for case, binary in fixtures:
            source = ROOT / 'tools/core_cases' / case
            label = f'{case}-{flag[2:]}'
            root = out / label
            root.mkdir()
            opt = dict(env, CC='clang')
            before = set(report.iterdir())
            made = run_kova([kova, 'build', flag, str(source)], cwd=root, env=opt, capture_output=True, timeout=60)
            if made.returncode != 0:
                failures.append((label, (made.stdout + made.stderr).decode(errors='replace')))
                continue
            record, = set(report.iterdir()) - before
            row = json.loads(record.read_bytes())
            assert row['built'] and row['closure_complete'] and not row['gaps'], row
            artifacts = [root / binary]
            artifacts.append(llvm_build(source, artifacts[0], [flag]))
            for artifact in artifacts:
                executable = artifact
                if case == 'c_stack_entries':
                    assert row['link'] == 'library' and set(row['admitted_roots']) == {'stack_direct', 'stack_relay'}, row
                    executable = artifact.parent / 'host'
                    cc_flags = ['-fsanitize=address'] if flag == '--sanitize' else []
                    cc = run_command(['clang', *cc_flags, '-std=c11', '-Wall', '-Wextra', '-Werror',
                                      '-I.', str(source / 'host.c'), str(artifact), '-pthread', '-lm', '-o', executable],
                                     cwd=artifact.parent, env=opt, capture_output=True, timeout=30)
                    assert cc.returncode == 0, cc
                ran = run_command([executable], cwd=artifact.parent, env=opt, capture_output=True, timeout=15)
                assert outcome(ran) == (0, b'', b''), (label, executable, ran)
            print(f'core: {label}: executed (L9 and LLVM)')
    assert not failures, '\n'.join(f'{label}: {error}' for label, error in failures)


# Handles: results boxed for C, `own` ones given up and freed, NULL as absence for `?T`.
C_HANDLES = ('c_handles', {'color_new', 'color_take', 'count_free', 'count_get', 'count_new', 'handle_drops', 'holder_free',
                           'holder_maybe', 'holder_new', 'holder_pick', 'holder_push', 'holder_renew', 'holder_sum', 'holder_sum_or',
                           'holder_take', 'holder_visit', 'shape_area', 'shape_dot', 'shape_free', 'shape_new', 'shape_take'},
             ('take', 'shape', 'visit'), b'handles agree\n')
# Handles holding C records aligned to 64 and 8192 bytes: their boxes start at that alignment.
C_OVERALIGNED_HANDLES = ('c_overaligned_handles', {f'{kind}_{verb}' for kind in ('wide', 'page')
                                                   for verb in ('new', 'maybe', 'set', 'get', 'renew', 'take')},
                         ('wide', 'page'), b'overaligned handles agree\n')


def c_entry_host(kova, out, env, report, llvm_build, case='c_entries',
                 exports=frozenset({'entry_bump', 'entry_fill', 'entry_maybe', 'entry_mix', 'entry_raw', 'entry_relays', 'entry_text', 'text_entry'}),
                 refused=('text', 'items', 'fill', 'bump', 'raw'), agree=b'entries agree\n'):
    """A real C host calls exports whose declarations convert counted, raw,
    writable and handle parameters; each NULL they refuse panics alike in
    core's and LLVM's library, and the entries C calls back through are not
    public symbols."""
    source = ROOT / 'tools/core_cases' / case
    for flag in ('--internal-checked-heap', '--sanitize'):
        outcomes = {}
        root = out / f'{case}-{flag[2:]}'
        root.mkdir()
        opt = dict(env, CC='clang')
        before = set(report.iterdir())
        made = run_kova([kova, 'build', flag, str(source)], cwd=root, env=opt, capture_output=True, timeout=60)
        assert made.returncode == 0, made
        record, = set(report.iterdir()) - before
        row = json.loads(record.read_bytes())
        assert row['built'] and row['link'] == 'library', row
        assert set(row['admitted_roots']) == exports, row
        assert row['closure_complete'] and not row['gaps'], row
        libraries = [root / f'lib{case}.a', llvm_build(source, root / f'lib{case}.a', [flag])]
        for library in libraries:
            symbols = run_command(['nm', '-g', '--defined-only', library], cwd=library.parent, capture_output=True, text=True, timeout=15)
            defined = {line.split()[-1] for line in symbols.stdout.splitlines() if line.count(' ') >= 2}
            assert {s for s in defined if not s.startswith('__')} == exports, (library, defined)
            host = library.parent / 'host'
            cc_flags = ['-fsanitize=address'] if flag == '--sanitize' else []
            cc = run_command(['clang', *cc_flags, '-std=c11', '-Wall', '-Wextra', '-Werror', '-I.', str(source / 'host.c'),
                              str(library), '-pthread', '-lm', '-o', host], cwd=library.parent, env=opt, capture_output=True, timeout=30)
            assert cc.returncode == 0, cc
            for run in ('', *refused):
                ran = run_command([host, *([run] if run else [])], cwd=library.parent, env=opt, capture_output=True, timeout=15)
                result = outcome(ran)
                if not run:
                    assert result == (0, agree, b''), (library, ran)
                else:
                    assert ran.returncode != 0 and result[2].startswith(b'panic: NULL for '), (library, run, ran)
                outcomes.setdefault(run, set()).add(result)
        print(f'core: C entry host {case} {flag[2:]}: executed (L9 and LLVM)')
        for run, seen in outcomes.items():
            assert len(seen) == 1, (case, flag, run, seen)


def c_library_threads(kova, out, env, report, llvm_build):
    """A C host's export call owns the runtime threads its tasks start, also
    when a worker or a foreign TLS destructor reenters through a C entry, and
    joins them before it returns, in each tier."""
    source = ROOT / 'tests/cases/c-abi/c_library_scoped_threads'
    exports = {'run_cpu_tasks', 'run_tasks', 'run_nested_tasks', 'run_tls_tasks'}
    for tier in ('dev', 'release'):
        for flag in ('--internal-checked-heap', '--sanitize'):
            flags = [*(['--release'] if tier == 'release' else []), flag]
            root = out / f'c-library-threads-{tier}-{flag[2:]}'
            root.mkdir()
            opt = dict(env, CC='clang')
            before = set(report.iterdir())
            made = run_kova([kova, 'build', *flags, str(source)], cwd=root, env=opt, capture_output=True, timeout=60)
            assert made.returncode == 0, made
            record, = set(report.iterdir()) - before
            row = json.loads(record.read_bytes())
            assert row['built'] and row['tier'] == tier and row['link'] == 'library', row
            assert set(row['admitted_roots']) == exports, row
            assert row['closure_complete'] and not row['gaps'], row
            for library in (root / 'libscoped_threads.a', llvm_build(source, root / 'libscoped_threads.a', flags)):
                host = library.parent / 'host'
                cc_flags = ['-fsanitize=address'] if flag == '--sanitize' else []
                cc = run_command(['clang', *cc_flags, '-std=c11', '-Wall', '-Wextra', '-Werror', '-I.', str(source / 'host.c'),
                                  str(library), '-pthread', '-lm', '-o', host], cwd=library.parent, env=opt, capture_output=True, timeout=30)
                assert cc.returncode == 0, cc
                ran = run_command([host], cwd=library.parent, env=opt, capture_output=True, timeout=15)
                assert outcome(ran) == (0, b'host threads returned to baseline after each call\n', b''), (library, ran)
            print(f'core: C library threads {tier} {flag[2:]}: executed (L9 and LLVM)')


@dataclass(frozen=True)
class Section:
    run: Callable[[Check], None]
    paths: tuple[str, ...]


def section(run, *, fixtures=(), cases=(), native=(), hosted=(), paths=()):
    """Route exact files or directories, including removed paths."""
    return Section(run, (*paths, *(f'tools/core_cases/{name}' for name in fixtures),
                         *(f'tests/cases/{name}' for name in cases),
                         *(f'tests/cases/native/{name}' for name in native),
                         *(name for name, _ in hosted)))


# Where C calls and entries are placed and lowered: a change there reruns the C sections.
C_ABI_SOURCES = ('src/core/abi.zig', 'src/core/abi', 'src/core/foreign.zig', 'src/core/c_entry.zig',
                 'compiler/src/abi', 'compiler/src/core/foreign_calls.kova', 'compiler/src/core/c_entries.kova',
                 'compiler/src/core/plan_foreign.kova')

# What a computed program or a section's casebook comes from.
COMPUTED_SOURCES = ('tools/core_casebook.py', 'tools/core_computed.py')
PROGRAM_SOURCES = (*COMPUTED_SOURCES, 'tools/core_programs.py')

# Put the longer sections first so they overlap when running the whole suite.
SECTIONS = {
    'scale': section(scale, paths=('bench/build_scale/gen.py', 'tools/core_casebook.py')),
    'iteration': section(iteration, native=(*ITERATION_CASES, *(f'dev_core_{case}' for case in ITERATION_VERDICTS),
                                           'native_iterator_read_capture', 'native_iterator_readonly_named_item',
                                           'native_shape_mut_values_write'),
                         cases=('memory/dev_mixed_addressed_binding',), hosted=ITERATION_TESTS,
                         paths=('bench/set/kova', 'tools/core_casebook.py')),
    'workloads': section(workloads, paths=('tools/core_casebook.py', 'bench/text_walks/kova', 'bench/lox/kova',
                                           'bench/json/kova', 'bench/sieve/kova', 'bench/sort/kova'), hosted=PROGRAM_TESTS,
                         cases=('programs/hello', 'encoding/json', 'encoding/json_error_literal')),
    'collections': section(collection_section, paths=('tools/core_casebook.py', 'bench/map/kova', 'bench/lru/kova',
                                                      'bench/trees/kova', 'bench/set/kova'),
                           cases=('collections/map_reserved', 'collections/set', 'collections/handle_map', 'programs/lru',
                                  'collections/written_map_key', 'collections/map', 'collections/map_optional_owner',
                                  'collections/handle_map_other', 'collections/map_optional_record_view',
                                  'expressions/dev_core_key_recipes', 'control-flow/dev_core_match_string',
                                  'expressions/dev_core_key_temporaries'),
                           native=('dev_core_recursive_tree', 'dev_core_map_views', 'native_shape_entries_optmut_get_merge'),
                           fixtures=('map_lookup_backing', 'written_key_members', 'key_projections')),
    'c-calls': section(c_calls, cases=('c-abi/dev_ptr_read_bytes', 'c-abi/dev_ptr_read_string', 'expressions/math_no_cache'),
                       fixtures=('c_program_export', 'c_records', 'c_indirect', 'c_nullable_pointers', 'c_varargs',
                                 'c_record_results', 'c_contexts', 'c_packed_operands', 'c_record_pointers',
                                 'discovery_foreign_operands', 'c_fault_site', 'c_link_name', 'c_pointer', 'c_record_classes',
                                 'c_stack_args', 'c_null_pointer', 'c_record_args', 'c_record_splits', 'c_record_args16',
                                 'c_mixed_args', 'c_record_align16', 'c_record_overaligned', 'c_record_entries',
                                 'c_record_realigned_entries', 'c_record_x87', 'c_stack_entries'),
                       paths=(*PROGRAM_SOURCES, *C_ABI_SOURCES)),
    'c-hosts': section(c_hosts, cases=('c-abi/c_library_scoped_threads',),
                       fixtures=('c_boundary', 'c_entries', C_HANDLES[0], C_OVERALIGNED_HANDLES[0], 'c_stack_args', 'c_heap_owner'),
                       paths=(*PROGRAM_SOURCES, *C_ABI_SOURCES)),
    'places': section(places_section, paths=COMPUTED_SOURCES, hosted=PLACE_TESTS,
                      cases=('memory/read_view_disjoint_fields', 'tooling/cleanup', 'memory/borrows',
                             'memory/narrowed_list_borrows', 'memory/borrowed_through_names'),
                      native=('native_held_list_item_read_view_result', 'native_nullable_view_callee',
                              'native_nullable_view_forward', 'native_nested_optional_view_address',
                              'native_nullable_stored_view', 'dev_core_writable_let', 'dev_core_compound_indexed_store',
                              *(f'dev_core_{case}' for case in PLACE_VERDICTS)),
                      fixtures=('result_view_layout', 'borrowed_index_backing', 'addressed_output', 'optional_place_injection',
                                'writable_local_slice', 'record_success', 'bound_success')),
    'ownership': section(ownership_section, paths=COMPUTED_SOURCES, hosted=OWNERSHIP_TESTS,
                          cases=('memory/mut_result', 'errors/try_field_move', 'memory/dev_boxed_drop_chain',
                                 'errors/dev_view_error_union', 'expressions/short_circuit_temporary_cleanup',
                                 'encoding/boxed_json_drop'),
                          native=('dev_core_cleanup_gap', 'dev_core_projected_take', 'dev_core_enum_cleanup',
                                  *(f'dev_core_{case}' for case in OWNERSHIP_VERDICTS)),
                          fixtures=('route_link_error', 'cleanup_unresolved', 'partial_large_record', 'own_param_early_return',
                                    'owner_entry_and_reentry', 'map_duplicate_key', 'set_duplicate_item', 'pass_group_error',
                                    'pass_mixed_errors', 'owned_projection')),
    'entries': section(entries, paths=PROGRAM_SOURCES, native=('dev_core_return_try_unit', 'dev_core_numeric'),
                       cases=('effects/dev_core_startup_args', 'effects/dev_core_main_owned_error',
                              'effects/dev_core_main_error_literal', 'effects/dev_core_io_test_root',
                              'effects/dev_core_written_test_image', 'effects/process_self', 'effects/dev_core_sim_test_root',
                              'c-abi/c_sources_std', 'c-abi/c_test_constructor_export', 'strings/dev_core_byte_text')),
    'io-traces': section(io_traces, paths=PROGRAM_SOURCES, native=('dev_core_trace', 'scalar_trace', 'scalar_expect'),
                         cases=('control-flow/iterators_plain_captures', 'tooling/dev_trace', 'tooling/dev_table_cleanup_trace',
                                'http/http_panic_site_task', 'effects/dev_core_file_read', 'effects/dev_core_walk',
                                'effects/dev_core_clock_bindings', 'effects/dev_core_sim_test_root',
                                'tooling/dev_core_run_copy', 'effects/read_all_limit', 'effects/fs_walk',
                                'concurrency/simulated', 'concurrency/task_cleanup_panic_site')),
    'layout': section(layout_section, paths=COMPUTED_SOURCES, cases=('memory/dev_array_init_stack',), native=('dev_core_call_pressure', 'dev_core_scale_parts'),
                      fixtures=('large_value_bindings', 'wide_record', 'large_array', 'many_arguments', 'many_arguments_mixed',
                                'wide_layout', 'wide_frame', 'object_arguments')),
    'numeric': section(numeric_section, paths=COMPUTED_SOURCES, hosted=NUMERIC_TESTS,
                       native=('dev_core_numeric', 'dev_core_numeric_bad_conversion', 'dev_core_numeric_bad_division')),
    'asan-lifetimes': section(asan_lifetimes, paths=PROGRAM_SOURCES, fixtures=('asan_lifetime',)),
    'bulk-memory': section(bulk_memory, fixtures=('large_array',), paths=(*PROGRAM_SOURCES, 'src/core/llvm.zig')),
    'text': section(text_images, paths=(*PROGRAM_SOURCES, 'bench/sort/kova'), hosted=TEXT_TESTS,
                    cases=('strings/dev_core_byte_text', 'effects/fs_walk', 'strings/dev_core_numeric_text',
                           'strings/dev_core_byte_bounds', 'strings/dev_core_text_range'),
                    fixtures=('octal_text', 'compared_optional_record', 'compared_owner', 'byte_text_temporary', 'byte_text_owned_interp',
                              'byte_text_owned_view', 'byte_text_temp_interp', 'byte_text_custom_owner', 'byte_text_owned_len',
                              'compared_owner_lifetime', 'optional_format', 'optional_format_nested', 'owned_array_items',
                              'owned_array_item_failures', 'byte_text_view_argument', 'inline_view_argument', 'empty_array_bounds')),
    'scalar': section(scalar_section, paths=COMPUTED_SOURCES, native=tuple(f'dev_core_{case}' for case in SCALAR_VERDICTS)),
    'discovery': section(discovery, paths=PROGRAM_SOURCES, fixtures=('discovery_through_gaps', 'discovery_callback_endian', 'discovery_clone',
                                              'discovery_clone_temporary', 'discovery_dynamic_format', 'discovery_derived_equality',
                                              'discovery_iterator_signature', 'discovery_witness')),
}
SMOKE = ('scalar', 'discovery')
SMOKE_FILES = ('tools/core_check.py', 'tools/no_core_dumps.py')
SMOKE_PREFIXES = ('src/core/', 'compiler/src/core/', 'tests/cases/native/dev_core_', 'tools/core_cases/')


def routed_sections(paths, *, shared_change=False):
    selected = {name for name, spec in SECTIONS.items()
                if any(path == prefix or path.startswith(prefix + '/') for prefix in spec.paths for path in paths)}
    if selected or shared_change or any(path in SMOKE_FILES or path.startswith(SMOKE_PREFIXES) for path in paths):
        selected.update(SMOKE)
    return tuple(name for name in SECTIONS if name in selected)


def run_section(name, kova, out):
    start = time.monotonic()
    SECTIONS[name].run(Check(kova, out / name))
    return time.monotonic() - start


def run_sections(kova, out, names, jobs):
    no_core_dumps()
    out.mkdir()
    failures = {}
    with ThreadPoolExecutor(max_workers=jobs) as pool:
        pending = {pool.submit(run_section, name, kova, out): name for name in names}
        for done in as_completed(pending):
            name = pending[done]
            try:
                seconds = done.result()
            except Exception as exc:
                failures[name] = exc
            else:
                print(f'core: {name} pass in {seconds:.1f}s', flush=True)
    if failures:
        # The end of the log is shown on failure. Do not bury tracebacks in another section's output.
        sys.stdout.flush()
        for name, exc in failures.items():
            print(f'core: {name} FAIL ({out / name})', file=sys.stderr)
            traceback.print_exception(exc)
        print(f'core: {len(names) - len(failures)}/{len(names)} sections passed; failed: {", ".join(sorted(failures))}')
        return 1
    if len(names) == len(SECTIONS):
        print('core: programs and tests agree with LLVM -O2, including C hosts and sanitizer faults')
    print(f'core: {len(names)}/{len(names)} sections passed')
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova', type=Path)
    parser.add_argument('out', type=Path)
    route = parser.add_mutually_exclusive_group(required=True)
    route.add_argument('--llvm-oracle', type=Path, help='reference compiler for the two LLVM probe commands')
    route.add_argument('--own-llvm', action='store_true',
                       help="compare with the compiler's own LLVM route: checks code generation only, not the shared stages")
    parser.add_argument('--sections', help='comma-separated section names (default: all)')
    parser.add_argument('--jobs', type=int, default=1, help='maximum concurrent sections (default: 1)')
    args = parser.parse_args(argv)
    if args.jobs < 1:
        parser.error('--jobs must be positive')
    names = set(args.sections.split(',')) if args.sections is not None else SECTIONS.keys()
    if unknown := names - SECTIONS.keys():
        parser.error(f'unknown section(s): {", ".join(sorted(map(repr, unknown)))}; choose from: {", ".join(SECTIONS)}')
    native = args.kova.resolve(strict=True)
    kova = Compilers(native, native if args.own_llvm else args.llvm_oracle.resolve(strict=True), verify_lowered=True)
    with kova.native.open('rb') as native, kova.llvm.open('rb') as reference:
        candidate = hashlib.file_digest(native, 'sha256').hexdigest()
        oracle = hashlib.file_digest(reference, 'sha256').hexdigest()
    if not args.own_llvm and (kova.native.samefile(kova.llvm) or candidate == oracle):
        parser.error('native and LLVM compilers must be distinct; --own-llvm compares one compiler with its own LLVM route')
    assets = kova.llvm.with_name('kova-runtime').resolve(strict=True)
    native_assets = kova.native.with_name('kova-runtime').resolve()
    runtime = Path(os.environ.get('KOVA_SELFHOST_RUNTIME_BIN', kova.native.parent)) / 'kova-runtime'
    if native_assets.exists() and runtime.resolve() != native_assets:
        parser.error('native runtime does not match the candidate install')
    image = assets / 'std-prefix.image'
    if (assets == runtime.resolve()) is not args.own_llvm or not image.is_file() or not image.stat().st_size:
        parser.error('expected the compiler\'s own runtime and std image' if args.own_llvm else
                     'expected an independent LLVM runtime and std image')
    print(f'core compilers: native={candidate} llvm={oracle} clang={oracle_clang()} assets={assets}', flush=True)
    if args.own_llvm:
        print('core: one compiler on both sides: agreement says nothing of its checker, Core lowering or optimiser', flush=True)
    return run_sections(kova, args.out.resolve(), tuple(name for name in SECTIONS if name in names), args.jobs)


if __name__ == '__main__':
    raise SystemExit(main())
