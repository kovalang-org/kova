#!/usr/bin/env python3
"""Check the checked-body facts census of the corpus and the benchmark builds.

`census` counts and validates every exported body of the corpus's checks and of
every executable-producing benchmark package's release build.
`profile` records opt-in allocation accounting and phase CPU for the timed inputs.
`matrix`, `probes`, `native` and `value` count the bodies of those qualification runs.
All paths created by this script belong to its caller's scratch directory.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
from shared_host import SHARED_HOST


def inputs(scratch, measurements=False, selected=()):
    sys.path.insert(0, str(ROOT / 'bench'))
    import build_cost
    from scoreboard_inputs import packages

    rows = [(name, src, actions) for src, name, actions in packages()
            if not measurements or name in ('sort', 'json')]
    rows += [(name, None, [name]) for name in build_cost.ONLY
             if not measurements or name in ('10k', '100k')]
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
    argv = [str(kova), 'build', '--out-dir=.', *(['--release'] if release else []), str(source)]
    log = work / 'build.log'
    with log.open('wb') as output, subprocess.Popen(argv, env=env, cwd=work, stdout=output,
                                                   stderr=subprocess.STDOUT) as proc:
        _, status, usage = os.wait4(proc.pid, 0)
        proc.returncode = os.waitstatus_to_exitcode(status)
    if proc.returncode != 0 or not product.is_file():
        raise RuntimeError(f'{work.name}: exit {proc.returncode}\n' + log.read_text(errors='replace'))
    if timed:
        return usage.ru_utime + usage.ru_stime, usage.ru_maxrss


def pin_compiler(kova, scratch, siblings=()):
    # An install in another test lane must not mix revisions in a long census.
    install = scratch / 'compiler'
    install.mkdir()
    for name in (kova.name, *siblings):
        source, destination = kova.with_name(name), install / name
        try:
            os.link(source, destination)
        except OSError:
            shutil.copy2(source, destination)
    (install / 'kova-runtime').symlink_to(kova.with_name('kova-runtime'), target_is_directory=True)
    return install / kova.name


def audit_cases(kova, scratch):
    pinned = pin_compiler(kova, scratch)
    return [str(kova.with_name('cases')), str(pinned), 'tests/cases', '--jobs=3']


def census_env(scratch, environ=os.environ):
    reports = scratch / 'reports'
    reports.mkdir(parents=True)
    return reports, {**environ, 'KOVA_INTERNAL_FACTS_CENSUS': str(reports)}


# Independent inventories from the reference checker with the whole image
# visible. Diagnostic checks discard concrete copies; build retains them,
# including collect<String> and the list and task helpers it reaches.
# case, command, checked, specialized, occurrences, actions, edges, transitions
WITNESSES = (
    ('memory/dev_facts_cleanup_agreement', 'check', 4, 0, 48, 12, 22, 6),
    ('concurrency/dev_facts_task_list', 'build', 2, 21, 43, 33, 18, 16),
)


def witness_report(reports, source, checked, specialized, rows, actions, edges, transitions):
    paths = list(reports.iterdir())
    if len(paths) != 1 or paths[0].suffix != '.json' or not paths[0].is_file() or paths[0].is_symlink():
        raise ValueError(f'expected one facts report, got {paths}')

    def unique(pairs):
        fields = dict(pairs)
        if len(fields) != len(pairs):
            raise ValueError('duplicate facts field')
        return fields

    report = json.loads(paths[0].read_text(), object_pairs_hook=unique)

    def counts(n, rows=0, actions=0):
        return dict(expected=n, exported=n, validated=n, rows=rows, actions=actions)

    cpu = report['profile']['check_cpu_ns']
    expected = dict(input=str(source.parent.resolve()),
                    counts=dict(checked=counts(checked, rows, actions), specialized=counts(specialized)),
                    profile=dict(check_cpu_ns=cpu, obligation_bodies=checked, obligation_edges=edges,
                                 obligation_transitions=transitions))
    # JSON distinguishes true, 1 and 1.0; Python equality does not.
    if type(cpu) is not int or cpu < 0 or json.dumps(report, sort_keys=True) != json.dumps(expected, sort_keys=True):
        raise ValueError(f'expected facts {expected}, got {report}')
    return report


def census(kova, scratch, filters):
    reports, env = census_env(scratch)
    cases = audit_cases(kova, scratch)
    kova = Path(cases[1])
    selections = ['--filter=' + ','.join(filters)] if filters else []
    subprocess.run([*cases, *selections, '--mode=check', f'--report={scratch / "check.jsonl"}'], env=env, cwd=ROOT, check=True)
    if filters:
        return summarize(reports, 'filtered corpus')
    # Check mode lacks the internal-module options of the ordinary test inputs.
    internal_cases = sorted(p.parent.name for p in (ROOT / 'tests/cases').glob('*/*/internals.txt'))
    if internal_cases:
        subprocess.run([*cases, '--filter=' + ','.join('=' + name for name in internal_cases)], env=env, cwd=ROOT,
                       check=True)
    # Include the concrete bodies actually demanded by the benchmark builds.
    for _, work, source, product, _ in inputs(scratch / 'benchmarks'):
        build(kova, work, source, product, True, environ=env)
    summarize(reports, 'corpus and benchmarks', specialized=True, details=True)


def summarize(reports, label, *, specialized=False, details=False):
    total = {'checked': {}, 'specialized': {}}
    inputs = edges = transitions = 0
    for path in sorted(reports.glob('*.json')):
        row = json.loads(path.read_text())
        inputs += 1
        profile = row['profile']
        if profile['obligation_bodies'] != row['counts']['checked']['validated']:
            raise RuntimeError(f'{row["input"]}: an exported template bypassed obligation checking')
        edges += profile['obligation_edges']
        transitions += profile['obligation_transitions']
        if details:
            print(json.dumps(row))
        for kind, counts in row['counts'].items():
            if counts['expected'] != counts['exported'] or counts['expected'] != counts['validated']:
                raise RuntimeError(f'{row["input"]}: {kind} census mismatch: {counts}')
            for key, count in counts.items():
                total[kind][key] = total[kind].get(key, 0) + count
    if not total['checked'].get('validated') or (specialized and not total['specialized'].get('validated')):
        raise RuntimeError(f'{label}: empty facts census: {total}')
    print(f'{label}: checked {edges} ownership edge inventories and {transitions} transitions '
          f'over {inputs} compiler invocations: {json.dumps(total)}', flush=True)


def qualify(kova, scratch, kind):
    reports, env = census_env(scratch)
    tools = ROOT / 'tools' / 'soundness'

    def queued(token):
        # On a shared host, its queue; elsewhere the command this one runs in has a delegated scope already.
        return [ROOT / 'tools' / 'heavy.sh', token, '--'] if SHARED_HOST else []

    kova = pin_compiler(kova, scratch, ('kova-threads', 'cases') if kind == 'native' else ())
    if kind == 'value':
        status = subprocess.run([*queued('test'), sys.executable, '-B', tools / 'value_fuzz.py',
                                 'run', '--seeds', '0..199', '-j', '2', '--kova', kova,
                                 '--out', scratch / 'value-fuzz'], env=env, cwd=ROOT)
        if status.returncode != 2:  # Known native declines are not facts failures.
            status.check_returncode()
    elif kind == 'native':
        zig = shutil.which('zig')
        if zig is None:
            raise RuntimeError('native probes require zig')
        subprocess.run([*queued('test'), sys.executable, '-B', ROOT / 'tests/probes/run.py', kova, zig,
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
    summarize(reports, kind, specialized=kind in ('value', 'native'))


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
    p.add_argument('mode', choices=('census', 'profile', 'matrix', 'probes', 'native', 'value'))
    p.add_argument('kova', type=Path)
    p.add_argument('scratch', type=Path)
    p.add_argument('--filter', action='append', default=[])
    a = p.parse_args()
    if a.mode == 'census':
        census(a.kova.resolve(), a.scratch.resolve(), a.filter)
    elif a.mode == 'profile':
        profile(a.kova.resolve(), a.scratch.resolve())
    else:
        qualify(a.kova.resolve(), a.scratch.resolve(), a.mode)


if __name__ == '__main__':
    main()
