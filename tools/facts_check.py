#!/usr/bin/env python3
"""Check the checked-body facts census of the corpus and the benchmark builds.

`census` counts and validates every exported body of the corpus's checks and of
every executable-producing benchmark package's release build.
`profile` records opt-in allocation accounting and phase CPU for the timed inputs.
`matrix`, `probes`, `native` and `value` count the bodies of those qualification runs.
All paths created by this script belong to its caller's scratch directory.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
from executable import copy_executable
from shared_host import SHARED_HOST


def benchmark_inputs(measurements=False):
    bench = str(ROOT / 'bench')
    if bench not in sys.path:
        sys.path.insert(0, bench)
    import build_cost
    from scoreboard_inputs import packages

    rows = [(name, src, actions) for src, name, actions in packages()
            if not measurements or name in ('sort', 'json')]
    rows += [(name, None, [name]) for name in build_cost.ONLY
             if not measurements or name in ('10k', '100k')]
    return rows


def inputs(scratch, measurements=False, selected=()):
    rows = benchmark_inputs(measurements)
    import build_cost
    for row, src, actions in rows:
        if selected and row not in selected:
            continue
        work = scratch / row
        work.mkdir(parents=True)
        source = work / 'input'
        if row in build_cost.SIZES:
            build_cost.write_package(source, build_cost.SIZES[row], seed=964)
        else:
            build_cost.stage(src or ROOT / 'bench' / row / 'kova', source, ('**/*.kova', 'kova.toml', '**/*.h', '**/*.c'))
        yield row, work, source, work / build_cost.manifest_name(source, row), actions


def build(kova, work, source, product, release, *, timed=False, environ=None):
    cache = work / 'cache'
    if cache.exists():
        shutil.rmtree(cache)
    product.unlink(missing_ok=True)
    env = {**(os.environ if environ is None else environ),
           'XDG_CACHE_HOME': str(cache), 'LC_ALL': 'C'}
    argv = [str(kova), 'build', '--out-dir=.', *(['--release', '--internal-verify-lowered'] if release else []), str(source)]
    log = work / 'build.log'
    with log.open('wb') as output, subprocess.Popen(argv, env=env, cwd=work, stdout=output,
                                                   stderr=subprocess.STDOUT) as proc:
        _, status, usage = os.wait4(proc.pid, 0)
        proc.returncode = os.waitstatus_to_exitcode(status)
    if proc.returncode != 0 or not product.is_file():
        raise RuntimeError(f'{work.name}: exit {proc.returncode}\n' + log.read_text(errors='replace'))
    if timed:
        return usage.ru_utime + usage.ru_stime, usage.ru_maxrss
    return argv


def pin_compiler(kova, scratch, siblings=()):
    # An install in another test lane must not mix revisions in a long census.
    install = scratch / 'compiler'
    install.mkdir()
    for name in (kova.name, *siblings):
        copy_executable(kova.with_name(name), install / name)
    (install / 'kova-runtime').symlink_to(kova.with_name('kova-runtime'), target_is_directory=True)
    return install / kova.name


def census_env(scratch, environ=os.environ):
    reports = scratch / 'reports'
    reports.mkdir(parents=True)
    return reports, {**environ, 'KOVA_INTERNAL_FACTS_CENSUS': str(reports)}


# Independent inventories from the reference checker with the whole image
# visible. Diagnostic checks discard concrete copies; build retains them,
# including collect<String> and the list and task helpers it reaches.
# The value of `cell.text = make(2)` is never pending: the indexes of a place run
# before it, so nothing between it and the store can leave it to be dropped.
# case, command, checked, specialized, occurrences, actions, edges, transitions
WITNESSES = (
    ('memory/dev_facts_cleanup_agreement', 'check', 4, 0, 48, 11, 22, 6),
    ('concurrency/dev_facts_task_list', 'build', 2, 21, 43, 33, 18, 16),
)


def read_json(path):
    def unique(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError('duplicate facts field')
        return fields

    if not path.is_file() or path.is_symlink():
        raise ValueError(f'invalid facts file: {path}')
    row = json.loads(path.read_bytes(), object_pairs_hook=unique)
    if not isinstance(row, dict):
        raise ValueError(f'{path}: expected a JSON object')
    return row


def invocation_report(reports, source):
    """One fresh directory per reporting action, never a shared pool of receipts."""
    paths = list(reports.iterdir())
    if reports.is_symlink() or len(paths) != 1 or paths[0].suffix != '.json':
        raise ValueError(f'expected one facts report in {reports}, got {paths}')
    return validate_report(read_json(paths[0]), source)


def validate_report(report, source):
    def counters(row, fields):
        if (not isinstance(row, dict) or row.keys() != set(fields.split())
                or any(type(n) is not int or n < 0 for n in row.values())):
            raise ValueError(f'{source}: invalid facts counters {row}')

    if (set(report) != {'input', 'counts', 'profile'} or report['input'] != str(source)
            or not isinstance(report['counts'], dict) or report['counts'].keys() != {'checked', 'specialized'}):
        raise ValueError(f'{source}: unexpected facts report {report}')
    for counts in report['counts'].values():
        counters(counts, 'expected exported validated rows actions')
    counters(report['profile'], 'check_cpu_ns obligation_bodies obligation_edges obligation_transitions')
    check_counts(report)
    return report


def check_counts(report):
    source = report['input']
    for kind, counts in report['counts'].items():
        if not counts['expected'] == counts['exported'] == counts['validated']:
            raise ValueError(f'{source}: {kind} census mismatch: {counts}')
    if report['profile']['obligation_bodies'] != report['counts']['checked']['validated']:
        raise ValueError(f'{source}: an exported template bypassed obligation checking')


def witness_report(reports, source, checked, specialized, rows, actions, edges, transitions):
    report = invocation_report(reports, source.parent.resolve())

    def counts(n, rows=0, actions=0):
        return dict(expected=n, exported=n, validated=n, rows=rows, actions=actions)

    cpu = report['profile']['check_cpu_ns']
    expected = dict(input=str(source.parent.resolve()),
                    counts=dict(checked=counts(checked, rows, actions), specialized=counts(specialized)),
                    profile=dict(check_cpu_ns=cpu, obligation_bodies=checked, obligation_edges=edges,
                                 obligation_transitions=transitions))
    if report != expected:
        raise ValueError(f'expected facts {expected}, got {report}')
    return report


def witness_runs(root, scratch):
    """Each witness, its input copied to a directory of its own under `scratch`, and how to check it there."""
    for case, command, *expected in WITNESSES:
        original = Path('tests/cases') / case / 'main.kova'
        work = scratch / case
        reports, env = census_env(work, {'XDG_CACHE_HOME': str(work / 'cache')})
        if command == 'build':
            # --no-cache keeps the installed packs. Count std helpers from source too.
            env['KOVA_INTERNAL_NO_STD_PACK'] = '1'
        source = work / original.name
        shutil.copyfile(root / original, source)

        def report(source=source, original=root / original, reports=reports, expected=expected):
            if source.read_bytes() != original.read_bytes():
                raise ValueError('compiler rewrote facts input')
            return witness_report(reports, source, *expected)
        yield original, command, [command, '--no-cache', source], env, report


def witnesses(kova, scratch):
    for path, _, argv, env, report in witness_runs(ROOT, scratch):
        subprocess.run([kova, *argv], cwd=argv[-1].parent, env=os.environ | env, check=True)
        try:
            report()
        except ValueError as error:
            raise SystemExit(f'{path}: {error}\nWITNESSES in tools/facts_check.py holds the expected counts') from None


# Discovery failures stop before the checker. Some diagnostics additionally
# check proposed edits; losing even one recheck must fail this census.
CHECK_REPORTS = {
    **dict.fromkeys('''err_standalone_c_import err_doc_broken_manifest err_deps err_deps_file_protocol
        err_deps_lines err_deps_theirs err_deps_url err_manifest err_manifest_keyword_name err_manifest_name
        err_manifest_quotes err_manifest_reserved_name err_path_deps_cycle err_path_deps_fields
        err_path_deps_from_git err_path_deps_layout err_path_deps_major err_deps_major err_deps_major_behind
        err_deps_major_deep err_deps_major_prerelease err_deps_major_raised err_deps_major_root
        err_deps_major_root_behind err_deps_major_several err_deps_major_source err_deps_prerelease
        err_version_prerelease err_c_target_pin'''.split(), 0),
    'err_c_pointers': 2, 'err_constant_named_type': 2, 'err_const_names': 3, 'err_struct_rename_scope': 3, 'err_as_cast': 13,
    'err_comparison_fixes': 2, 'err_eq': 3, 'err_http': 2, 'err_optional_indirect_repair': 2,
    'err_integer_advice': 11, 'err_wide_casts': 7,
    'err_expression_module_dot': 13, 'err_fix_beside_unformatted': 3, 'err_fix_beside_warning': 2,
    'err_type_module_dot': 32, 'err_module_qualifiers': 12, 'err_package_qualifiers': 3,
    'err_field_mode': 4, 'err_syntax_declared_types': 5, 'err_parse': 3, 'err_fix_over_unread': 4,
}


def inventory(folder, expected):
    actual = {p.name for p in folder.iterdir()}
    difference = actual ^ set(expected)
    if folder.is_symlink() or difference:
        raise ValueError(f'{folder}: wrong facts inventory: {sorted(difference)}')


def check_reports(case):
    import check_cases

    return 0 if check_cases.target_refusal(case) else CHECK_REPORTS.get(case.name, 1)


def case_command(case, mode, action):
    import case_files
    import run_cases

    name = case.name
    dev = name.startswith('dev_')
    target = case_files.target(case)
    repeats = count = 1
    if mode == 'check':
        argv = ['check', *([] if dev else ['--release']), target]
        count = check_reports(case)
        if count == 0:
            repeats = 2  # Discovery errors are compared in both orders too.
    elif action['kind'] == 'format':
        # Writing formatters check the copy twice. Only probes that
        # need inferred annotations also invoke the checker.
        writes = dev or name.startswith('fmt_')
        argv = ['check', *([] if writes else ['--internal-format-probe']), target]
        if writes:
            repeats = 2
    else:
        flag = '--internals=' + (case / 'internals.txt').read_text().strip()
        if flag not in action['compiler_flags']:
            raise ValueError(f'{name}: missing {flag}')
        # A tests.txt line can name files, which then replace the case itself.
        flags = run_cases.variant(action['variant'])[1] if action['kind'] == 'test_variant' else []
        argv = ['test', *action['compiler_flags'], *([f for f in flags if not f.startswith('-')] or [target])]
    return argv, repeats, count


def case_reports(work, paths, mode, directory):
    import case_snapshot
    import check_cases
    import chunks

    report = work / 'actions.jsonl'
    lines = (work / 'run.log').read_text().splitlines()
    errors = check_cases.validate(report, paths, lines, mode, verify_lowered=mode == 'ordinary')
    if errors:
        raise ValueError('; '.join(errors))
    rows = chunks.case_rows(report, paths)
    reports = work / 'reports'
    inventory(reports, {name for name, row in rows.items() if row['status'] == 'pass'})
    for name, row in rows.items():
        actions = row['timing']['actions']
        if not actions:
            continue
        case = paths[name]
        dev = name.startswith('dev_')
        expected = set()
        for i, action in enumerate(actions):
            argv, repeats, count = case_command(case, mode, action)
            calls = action['commands']
            if mode == 'check' and isinstance(calls, list) and len(calls) == 2:
                repeats = 2  # what the first check reports is compared with a check in the other order
            if not isinstance(calls, list) or len(calls) != repeats:
                raise ValueError(f'{name}: expected {repeats} calls of {argv}')
            for j, call in enumerate(calls):
                source = Path(call['input'])
                staged = directory / name if directory else case
                copied = dev or action['kind'] == 'format'
                if (call['argv'] != argv or not source.is_absolute() or source.name != name
                        or (not copied and source != staged)):
                    raise ValueError(f'{name}: unexpected facts command {call}')
                expected.add(f'{i}.{j}')
                folder = reports / name / f'{i}.{j}'
                files = sorted(folder.iterdir())
                if folder.is_symlink() or len(files) != count or any(p.suffix != '.json' for p in files):
                    raise ValueError(f'{folder}: expected {count} facts reports, got {files}')
                for path in files:
                    report = read_json(path)
                    if path.name == 'syntax.json' and '--internal-format-probe' in argv and report == {'syntax_only': str(source)}:
                        continue
                    validate_report(report, source)
                    if (action['kind'] == 'test_default' and not report['counts']['checked']['validated']
                            and case_snapshot.ran_tests(check_cases.expected(case)[0])):
                        raise ValueError(f'{name}: tests ran but no checked bodies')
                    yield report
        inventory(reports / name, expected)


def benchmark_reports(work, scratch, names):
    inventory(work, names)
    for name in names:
        source = scratch / 'benchmarks' / name / 'input'
        receipt = work / name
        expected = ['build', '--out-dir=.', '--release', '--internal-verify-lowered', str(source)]
        if read_json(receipt / 'build.json') != {'argv': expected}:
            raise ValueError(f'{name}: expected {expected}')
        report = invocation_report(receipt / 'reports', source)
        if not all(counts['validated'] for counts in report['counts'].values()):
            raise ValueError(f'{name}: missing checked or specialized bodies')
        yield report


def census_rows(work, scratch, paths, identity):
    if read_json(work / 'identity.json') != identity:
        raise ValueError('wrong facts compiler, runtime or case runner')
    yield from case_reports(work / 'check', paths, 'check', None)
    internal = {name: path for name, path in paths.items() if (path / 'internals.txt').is_file()}
    yield from case_reports(work / 'ordinary', internal, 'ordinary', scratch / 'ordinary')
    yield from benchmark_reports(work / 'benchmarks', scratch, [name for name, _, _ in benchmark_inputs()])


def census(kova, scratch, filters, runner, receipts):
    sys.path.insert(0, str(ROOT / 'tools/gate'))
    import chunks
    import verdicts

    scratch.mkdir(parents=True, exist_ok=True)
    work = receipts or scratch / 'census'
    work.mkdir(parents=True)
    runner = runner or chunks.PYTHON_RUNNER
    identity = dict(compiler=verdicts.compiler_digest(kova), runner=verdicts.compiler_digest(runner),
                    runtime=str(kova.with_name('kova-runtime').resolve(strict=True)))
    (work / 'identity.json').write_text(json.dumps(identity))
    paths = chunks.case_paths(ROOT)

    def run(mode, names=None):
        folder = work / mode
        directory = ROOT / 'tests/cases'
        if names is not None:
            directory = scratch / mode
            chunks.stage_cases(paths, directory, names)
        _, env = census_env(folder)
        argv = [sys.executable, '-B', runner, kova, directory, '--jobs=3', '--mode=' + mode,
                f'--report={folder / "actions.jsonl"}']
        if mode == 'ordinary':
            argv.append('--verify-lowered')
        with (folder / 'run.log').open('xb') as output:
            status = subprocess.run(argv, env=env, cwd=ROOT, stdout=output)
        print((folder / 'run.log').read_text(), end='', flush=True)
        status.check_returncode()

    if filters:
        selected = {name: paths[name] for name in chunks.select(paths, ','.join(filters).split(','))}
        run('check', selected)
        staged = {name: scratch / 'check' / name for name in selected}
        rows = case_reports(work / 'check', staged, 'check', None)
        if staged and all(check_reports(case) == 0 for case in staged.values()):
            # Validate the command and directory inventories even for a filter
            # selecting only refusals. The full corpus must still check bodies.
            inventory(work / 'check' / 'reports', staged)
            if list(rows):
                raise ValueError('unexpected reports before checking')
            print('filtered corpus: refused before checking; no facts reports expected')
            return
        return summarize_rows(rows, 'filtered corpus')
    run('check')
    run('ordinary', [name for name, path in paths.items() if (path / 'internals.txt').is_file()])
    for name, folder, source, product, _ in inputs(scratch / 'benchmarks'):
        receipt = work / 'benchmarks' / name
        _, env = census_env(receipt)
        argv = build(kova, folder, source, product, True, environ=env)
        (receipt / 'build.json').write_text(json.dumps(dict(argv=argv[1:])))
    if not receipts:
        summarize_rows(census_rows(work, scratch, paths, identity), 'corpus and benchmarks', specialized=True, details=True)


def summarize(reports, label, *, specialized=False, details=False):
    # The older reference reports carry additional allocation and table counters.
    def rows():
        for path in sorted(reports.glob('*.json')):
            report = read_json(path)
            check_counts(report)
            yield report

    summarize_rows(rows(), label, specialized=specialized, details=details)


def summarize_rows(rows, label, *, specialized=False, details=False):
    total = {'checked': {}, 'specialized': {}}
    inputs = edges = transitions = 0
    for row in rows:
        inputs += 1
        profile = row['profile']
        edges += profile['obligation_edges']
        transitions += profile['obligation_transitions']
        if details:
            print(json.dumps(row))
        for kind, counts in row['counts'].items():
            for key, count in counts.items():
                total[kind][key] = total[kind].get(key, 0) + count
    if not total['checked'].get('validated') or (specialized and not total['specialized'].get('validated')):
        raise RuntimeError(f'{label}: empty facts census: {total}')
    print(f'{label}: checked {edges} ownership edge inventories and {transitions} transitions '
          f'over {inputs} compiler invocations: {json.dumps(total)}', flush=True)


def queued(token):
    # On other hosts the enclosing command already has a delegated scope.
    return [ROOT / 'tools' / 'heavy.sh', token, '--'] if SHARED_HOST else []


def matrix_reports(db, generated, reports, completion):
    """Each verdict commits all the files published before the next check was permitted."""
    from soundness.driver import verdict

    files = {path.name for path in reports.iterdir()}
    missing = set(generated)
    accepted = 0
    for kind, row, data in db.execute('SELECT kind, id, data FROM receipt'):
        if kind != 'check' or row not in missing:
            raise ValueError(f'unexpected matrix receipt: {kind} {row}')
        missing.remove(row)
        result, fields, (source, names) = json.loads(data)
        entry = generated[row]
        # A resumed row skips the compiler. Reapply the generated diagnostic
        # requirements rather than trusting the saved outcome alone.
        rejected = fields is None
        codes = set(result[3].split(',')) if rejected else set()
        wanted, _ = verdict(row, [entry['expect']], (int(rejected), codes, ''))
        if (wanted[5] == 'fail' or result != list(wanted) or wanted[1] != entry['expected']
                or (not rejected and fields[0] != entry['group'])):
            raise ValueError(f'{row}: wrong matrix verdict')
        accepted += not rejected
        if not Path(source).is_absolute() or not isinstance(names, list) or not names:
            raise ValueError(f'{row}: missing facts census')
        checked = 0
        for name in names:
            if name not in files or not name.endswith('.json'):
                raise ValueError(f'{row}: missing or repeated facts report: {name}')
            files.remove(name)
            report = validate_report(read_json(reports / name), source)
            checked += report['counts']['checked']['validated']
            yield report
        # A successful generated test always contributes a body. A rejected
        # package can have only erred bodies, which do not export facts.
        if fields is not None and not checked:
            raise ValueError(f'{row}: empty census for accepted test')
    if missing or files or db.execute('SELECT 1 FROM check_retry LIMIT 1').fetchone():
        raise ValueError(f'incomplete matrix: {len(missing)} missing rows, {len(files)} unclaimed reports or pending retries')
    total = len(generated)
    summary = f'{total} verdicts: {accepted} accepted, {total - accepted} expected rejects, 0 failed'
    if [line for line in completion if ' verdicts:' in line] != [summary]:
        raise ValueError(f'expected {summary}')


def value_command(kova, scratch, root=ROOT):
    return [*queued('test'), sys.executable, '-B', root / 'tools/soundness/value_fuzz.py',
            'run', '--seeds', '0..199', '-j', '2', '--kova', kova,
            '--out', scratch / 'value-fuzz', '--facts', scratch / 'reports']


def value_reports(scratch, digest, runtime, status, seeds=range(200)):
    soundness = str(ROOT / 'tools/soundness')
    if soundness not in sys.path:
        sys.path.insert(0, soundness)
    import value_fuzz as vf

    reports = scratch / 'reports'
    identity = dict(compiler=digest, runtime=str(runtime), generator=vf.STAMP)
    if read_json(reports / 'identity.json') != identity:
        raise ValueError('wrong facts compiler, runtime or value generator')
    if reports.is_symlink() or {p.name for p in reports.iterdir()} != {'identity.json', *map(str, seeds)}:
        raise ValueError('wrong facts seed inventory')
    known = vf.known_declines()
    results = ['seed\troute\tclass\tsignature']
    declined = False
    for seed in seeds:
        work = reports / str(seed)
        receipt = read_json(work / 'actions.json')
        source = Path(receipt['input'])
        actions = receipt['actions']
        if not isinstance(actions, list) or not source.is_absolute() or source.name != str(seed) or work.is_symlink():
            raise ValueError(f'seed {seed}: wrong facts input')
        prog = vf.program(seed)
        release = ['--internal-verify-lowered', '--release']
        expected = [['check', '.'], ['test', *release, '--internal-checked-heap', '.']]
        if prog.spawns():
            expected.append(['test', *release, '--sanitize=thread', '.'])
        if prog.vectors():
            expected.append(['test', '--internal-verify-lowered', '.'])
        if prog.main:
            expected.append(['run', *release, '.'])
        outcome = 'pass\tpass'
        for index, argv in enumerate(expected):
            if index >= len(actions) or actions[index]['argv'] != argv:
                raise ValueError(f'seed {seed}: expected {argv}')
            action = actions[index]
            rc, out = action['rc'], action['output']
            if type(rc) is not int or not isinstance(out, str):
                raise ValueError(f'seed {seed}: invalid completion')
            # Even a native decline follows checking. Only the remaining commands
            # of that seed are skipped; no executed command may omit its report.
            report = invocation_report(work / str(index), source)
            if not report['counts']['checked']['validated']:
                raise ValueError(f'seed {seed}: empty checked inventory for {argv}')
            # Diagnostic checks discard concrete copies. Every test or run
            # in this generator reaches specialized bodies, even for one unit.
            if index and not report['counts']['specialized']['validated']:
                raise ValueError(f'seed {seed}: empty specialized inventory for {argv}')
            yield report
            sig = vf.signature(rc, out, argv[0])
            if rc == 0 and sig == 'pass' and (index or not vf.diagnostic_codes(out)):
                continue
            if (not index or rc != 125 or vf.PANIC.search(out)
                    or vf.blockers(out, argv[0]) != vf.blockers(out)
                    or vf.sort_run(sig, out, known).cls != 'declined'):
                raise ValueError(f'seed {seed}: {argv} exit {rc}: {sig}')
            outcome = 'declined\t' + sig
            declined = True
            break
        files = {'actions.json', *map(str, range(index + 1))}
        if len(actions) != index + 1 or {p.name for p in work.iterdir()} != files:
            raise ValueError(f'seed {seed}: extra actions or reports')
        results.append(f'{seed}\tdefault\t{outcome}')
    if (scratch / 'value-fuzz/results.tsv').read_text().splitlines() != results or status != (2 if declined else 0):
        raise ValueError(f'value results disagree with actions or exit {status}')


def qualify(kova, scratch, kind):
    if kind == 'value':
        scratch.mkdir(parents=True, exist_ok=True)
        kova = pin_compiler(kova, scratch)
        with kova.open('rb') as binary:
            digest = hashlib.file_digest(binary, 'sha256').hexdigest()
        runtime = kova.with_name('kova-runtime').resolve(strict=True)
        status = subprocess.run(value_command(kova, scratch), cwd=ROOT)
        if status.returncode not in (0, 2):
            status.check_returncode()
        return summarize_rows(value_reports(scratch, digest, runtime, status.returncode), kind, specialized=True)

    reports, env = census_env(scratch)
    tools = ROOT / 'tools' / 'soundness'
    kova = pin_compiler(kova, scratch, ('kova-threads',) if kind == 'native' else ())
    if kind == 'native':
        subprocess.run([*queued('test'), sys.executable, '-B', ROOT / 'tests/probes/run.py', kova,
                        '--tier=full', '--timings=' + str(scratch / 'native-probes.tsv')],
                       env=env, cwd=ROOT, check=True)
    else:
        programs = scratch / 'programs'
        if kind == 'matrix':
            subprocess.run([sys.executable, '-B', tools / 'gen.py', programs], cwd=ROOT, check=True)
        else:
            programs = tools / 'probes'
        command = [sys.executable, '-B', tools / 'run.py', programs, '--kova', kova, '-j', '3',
                   '--receipts', scratch / 'receipts', '--verdict-only', '--seconds', '520']
        if kind != 'matrix':
            command += ['--work', scratch / 'programs']
        stalls = 0
        progress = 0
        while True:
            status = subprocess.run([*queued('cases'), *command], env=env, cwd=ROOT)
            if status.returncode != 75:
                status.check_returncode()
                break
            current = sum(1 for _ in reports.glob('*.json'))
            stalls = 0 if current > progress else stalls + 1
            if stalls == 2:
                raise RuntimeError(f'{kind}: no facts reports in two consecutive windows')
            progress = current
    summarize(reports, kind, specialized=kind == 'native')


def profile(kova, scratch):
    for name, work, source, product, _ in inputs(scratch, measurements=True):
        reports = work / 'reports'
        reports.mkdir()
        env = {**os.environ, 'KOVA_INTERNAL_FACTS_CENSUS': str(reports)}
        cpu, rss = build(kova, work, source, product, False, timed=True, environ=env)
        print(json.dumps(dict(name=name, cpu_s=cpu, rss_kib=rss, reports=[
            json.loads(report.read_text()) for report in sorted(reports.glob('*.json'))
        ])), flush=True)


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('mode', choices=('census', 'witnesses', 'profile', 'matrix', 'probes', 'native', 'value'))
    p.add_argument('kova', type=Path)
    p.add_argument('scratch', type=Path)
    p.add_argument('--runner', type=Path)
    p.add_argument('--receipts', type=Path)
    p.add_argument('--filter', action='append', default=[])
    a = p.parse_args()
    if a.mode == 'census':
        census(a.kova.resolve(), a.scratch.resolve(), a.filter, a.runner, a.receipts)
    elif a.mode == 'witnesses':
        witnesses(a.kova.resolve(), a.scratch.resolve())
    elif a.mode == 'profile':
        profile(a.kova.resolve(), a.scratch.resolve())
    else:
        qualify(a.kova.resolve(), a.scratch.resolve(), a.mode)


if __name__ == '__main__':
    main()
