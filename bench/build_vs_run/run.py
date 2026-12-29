#!/usr/bin/env python3
"""Build speed against run speed of three programs and their peers in other languages. Every answer is checked before the
first timer starts."""
import argparse
from datetime import datetime, timezone
import gzip
import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess as sp
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from common import ROOT, capture, measured  # noqa: E402
from build_vs_run import builds  # noqa: E402
from build_vs_run.builds import CACHE, CONFIGURE, KOVA_LANES, LANES, SOURCES, SUITES, TOOLS, WARM  # noqa: E402
from scoreboard_inputs import digest  # noqa: E402
from build_vs_run.checks import check_regressions, jq_checks, markdown_checks, one_cpu, terminal_checks  # noqa: E402
from build_vs_run.measure import LANGUAGE, chart, measure  # noqa: E402

CHECK = {'kmark': markdown_checks, 'kjq': jq_checks, 'kvt': terminal_checks}
GROUPS = {'commonmark': 'kmark', 'jq': 'kjq', 'terminal': 'kvt'}


def select(only, check):
    selected = {}
    for group, suite in GROUPS.items():
        names = SUITES[suite]
        if not only or group in only:
            selected[suite] = names
        elif set(only).intersection(names):
            # Penalties depend on the other times. Screen checks need every voter.
            selected[suite] = (names if not check or suite == 'kvt' else
                               [n for n in names if n == names[0] or n in only])
    return selected


def versions(work, names):
    queries = {'cc': ['cc --version', 'ld --version', 'make --version', 'cmake --version'],
               'blood': ['blood --version', 'clang --version'], 'go': ['go version'],
               'rust': ['rustc --version', 'cargo --version'], 'kova': ['kova version'], 'node': ['node --version']}
    result = {}
    for tool in sorted({'cc', *(LANES[n][0] for n in names)}):
        env = builds.environment(tool, work / 'versions')
        result[tool] = [sp.check_output(q.split(), env=env, text=True).splitlines()[0]
                        for q in queries.get(tool, ['zig version'])]
    return result


def commands(names):
    return {n: dict(configure=CONFIGURE.get(n), build=LANES[n][1]) for n in names}


def peer_files():
    here = builds.HERE
    files = [here / name for name in ('checks.py', 'builds.py', 'measure.py', 'vtebench.json', 'unicode-dropped.txt')]
    files.extend(p for folder in ('drivers', 'warm') for p in (here / folder).rglob('*') if p.is_file())
    return {str(p.relative_to(here)): digest(p) for p in files}


def receipt(work, names, repeats):
    data = dict(started=datetime.now(timezone.utc).isoformat(), kernel=platform.release(),
                cpu=next(s.split(':', 1)[1].strip() for s in Path('/proc/cpuinfo').read_text().splitlines()
                         if s.startswith('model name')), affinity=sorted(os.sched_getaffinity(0)),
                memory=Path('/proc/meminfo').read_text().splitlines()[0], system=platform.freedesktop_os_release(),
                commit=capture('git', '-C', ROOT, 'rev-parse', 'HEAD'),
                dirty=bool(capture('git', '-C', ROOT, 'diff', 'HEAD', '--name-only')),
                sources=SOURCES, tools=TOOLS, peer_files=peer_files(), versions=versions(work, names), warm=WARM,
                repeats=repeats, rough=repeats == 1,
                commands=commands(names))
    if 'kova' in data['versions']:
        data['kova_sha256'] = digest(builds.KOVA)
    return data


def origin(name):
    """The pinned source a program is built from."""
    return 'blood' if name in builds.PACKAGES else name.split('+')[0]


def label(data):
    """What the chart's reader needs to know of the run: its date, repeats and toolchains."""
    base = data.get('peers', data)
    tools = base.get('tools', TOOLS)
    toolchains = ', '.join(f'{LANGUAGE[tool]} {tools[tool][0]}' if tool in tools else lines[0]
                           for tool, lines in base['versions'].items() if tool != 'kova' or 'peers' not in data)
    date = base['started'][:10]
    if 'peers' in data:
        date = 'Peers ' + date
        for name, started in base.get('refreshed', {}).items():
            date += f', {name} {started[:10]}'
        for suite, run in data['kova_runs'].items():
            toolchains += f"; {suite}: {run['version']} on {run['started'][:10]}"
    return (f"{date}, {'rough, one repeat' if data['rough'] else 'median of three repeats'}. "
            f'{toolchains}. Cold release build and release runs. x = C wall time / program wall time. '
            'run_limited marks a 120 s cap.')


def save(path, data):
    path.write_text(json.dumps(data, indent=2, default=str) + '\n')


def load(folder, name):
    path = folder / f'{name}.json'
    with (path.open() if path.exists() else gzip.open(str(path) + '.gz')) as f:
        return json.load(f)


def kova_run(data, suite):
    # Published receipts can identify a release more precisely than `kova version`.
    version = 'Kova ' + data['release'].removeprefix('v') if 'release' in data else data['versions']['kova'][0]
    return dict(started=data.get('suite_starts', {}).get(suite, data['started']), version=version,
                sha256=data['kova_sha256'])


def reuse(folder, data, inputs, fresh=frozenset()):
    """The stored results, with `data` naming their peers. A peer keeps its samples only if its compiler, source and
    command are the same; those in `fresh` are measured again."""
    previous = load(folder, 'machine')
    base = previous.get('peers', previous)
    for key in ('cpu', 'affinity', 'repeats', 'kernel', 'warm'):
        if base[key] != data[key]:
            raise ValueError(f'--peers: different {key}')
    if base['versions']['cc'] != data['versions']['cc']:
        raise ValueError('--peers: different system tools')
    if 'peer_files' in previous:
        if previous['peer_files'] != data['peer_files']:
            raise ValueError('--peers: different drivers, checks or measurements')
    else:
        # Older runs predate the Kova syntax migration and vote cache. Their drivers,
        # recordings and timing code must still match the clean checkout that ran them.
        paths = ['drivers', 'warm', 'measure.py', 'vtebench.json', 'unicode-dropped.txt']
        if (base['dirty'] or sp.call(['git', 'diff', '--quiet', base['commit'], '--', *paths], cwd=builds.HERE)
                or capture('git', '-C', builds.HERE, 'ls-files', '--others', '--', *paths)):
            raise ValueError('--peers: cannot verify original drivers and recordings')
    # Kova programs and fresh peers may move to newer versions. What a kept peer or an input uses may not.
    kept = LANES.keys() - KOVA_LANES - fresh
    for key, used in (('tools', lambda n: LANES[n][0]), ('sources', origin)):
        movable = ({used(n) for n in fresh} | SUITES.keys()) - {used(n) for n in kept}
        if any(base[key].get(n) != data[key].get(n) for n in (base[key].keys() | data[key].keys()) - movable):
            raise ValueError(f'--peers: different {key}')
    for name, command in commands(kept).items():
        if base['commands'].get(name) != command:
            raise ValueError(f'--peers: different commands for {name}')
    if fresh:
        base = dict(base, tools=data['tools'], commands=base['commands'] | commands(fresh),
                    sources=base['sources'] | {origin(n): data['sources'][origin(n)] for n in fresh},
                    versions=base['versions'] | {LANES[n][0]: data['versions'][LANES[n][0]] for n in fresh},
                    refreshed=base.get('refreshed', {}) | {n: data['started'] for n in sorted(fresh)})
    stored = {suite: load(folder, suite) for suite in SUITES}
    data['peers'] = base
    data['kova_runs'] = {}
    data['sources'] = data['sources'].copy()
    for suite, result in stored.items():
        if suite not in inputs:
            data['sources'][suite] = previous['sources'][suite]
        if set(result['programs']) != set(SUITES[suite]):
            raise ValueError(f'--peers: different programs for {suite}')
        for name, row in result['programs'].items():
            if (len(row['builds']) != data['repeats'] or row['runs'].keys() != result['cases'].keys()
                    or any(len(samples) != data['repeats'] for samples in row['runs'].values())):
                raise ValueError(f'--peers: incomplete samples for {name}')
        if suite in inputs:
            if result['cases'] != inputs[suite]:
                raise ValueError(f'--peers: different cases for {suite}')
            result.setdefault('peer_host', result['host'])
            data['kova_runs'][suite] = kova_run(data, suite)
        else:
            data['kova_runs'][suite] = previous.get('kova_runs', {}).get(suite) or kova_run(base, suite)
    return stored


def publish(out, work, checked, repeats, peers=None):
    data = receipt(work, [name for programs, _, _ in checked.values() for name in programs], repeats)
    inputs = {}
    for suite, (_, cases, _) in checked.items():
        # Paths in the receipt are relative to the reproducible input trees, never the host.
        text = json.dumps({k: c._asdict() for k, c in cases.items()}, default=str)
        inputs[suite] = json.loads(text.replace(str(work), '$WORK').replace(str(CACHE), '$CACHE'))
    fresh = {name for programs, _, _ in checked.values() for name in programs} - KOVA_LANES
    stored = reuse(peers, data, inputs, fresh) if peers else {}
    for suite, result in stored.items():
        for name, check in (checked[suite][2] if suite in checked else {}).items():
            kept = name not in checked[suite][0]
            if kept and set(check['wrong']) != set(result['programs'][name]['check']['wrong']):
                raise ValueError(f'--peers: different answers from {name}')
    save(out / 'machine.json', data)
    for suite in stored.keys() - checked.keys():
        save(out / f'{suite}.json', stored[suite])
    for suite, (programs, cases, checks) in checked.items():
        result = stored.setdefault(suite, dict(rough=repeats == 1, cases=inputs[suite], programs={}))
        for rows, host in measure(work, suite, programs, cases, checks, repeats):
            for name, cmd in programs.items():
                rows[name].update(command=[LANES[name][2], *cmd[1:]], sha256=digest(cmd[0]))
            result['programs'].update(rows)
            result['host'] = host
            save(out / f'{suite}.json', result)
    release = {'_': label(data)}
    for suite, result in stored.items():
        release[suite] = chart(suite, result['programs'])
    save(out / 'release.json', release)
    print(out / 'release.json')


def screen_key(work):
    """Everything that produces a terminal vote, except Kova itself."""
    # The C drivers use system headers and shared libraries; Blood also invokes system Clang.
    # Without a package inventory, check the voters live.
    if shutil.which('rpm'):
        packages = sp.check_output(['rpm', '-qa'])
    elif shutil.which('dpkg-query'):
        packages = sp.check_output(['dpkg-query', '-W'])
    else:
        return None
    inventory = hashlib.sha256(b'\n'.join(sorted(packages.splitlines()))).hexdigest()
    return dict(files=peer_files(), tools=TOOLS,
                sources={n: s for n, s in SOURCES.items() if n not in SUITES},
                system=versions(work, []), kernel=platform.release(), packages=inventory,
                cpu=platform.machine(), affinity=sorted(os.sched_getaffinity(0)))


def saved_screens(folder, key):
    if not folder or not key:
        return None
    result = load(folder, 'kvt')
    check = result['programs']['kvt']['check']
    if check.get('screen_key') != key:
        return None
    screens = check['screens']
    names = set(SUITES['kvt']) - KOVA_LANES
    cases = result['cases']
    if (set(screens) != {case + suffix for case in cases for suffix in ['', *(f'.{i}' for i in range(1, 9))]}
            or any(set(outputs) != names for outputs in screens.values())):
        raise ValueError('--peers: incomplete terminal votes')
    return screens


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path, help='directory for the results; must not exist')
    parser.add_argument('--kova', type=measured, help='the kova to measure, built as released (tools/kova_at.py --release-exact)')
    parser.add_argument('--apps', type=Path, help='directory with Git checkouts of kmark, kjq and kvt to build instead '
                        'of fetching them; the revisions stay those of sources.json')
    parser.add_argument('--peers', type=Path, metavar='DIR', help='time only Kova and the peers that --only '
                        'names, reusing the others from a complete run')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--check', action='store_true', help='only build and compare outputs')
    mode.add_argument('--rough', action='store_true', help='one repeat instead of three')
    parser.add_argument('--only', nargs='+', metavar='NAME', choices=sorted(set(GROUPS) | set(LANES)),
                        help='suites (commonmark, jq, terminal) or implementations')
    args = parser.parse_args()
    selected = select(args.only, args.check)
    fresh = set(args.only or ()) - KOVA_LANES - GROUPS.keys()
    if args.peers:
        if args.check:
            parser.error('--peers is for timing, not --check')
        # Check each selected program against its reference or voters.
        selected = select(selected.keys() | fresh, True)
    if (platform.system(), platform.machine()) != ('Linux', 'x86_64'):
        parser.error('the pinned toolchains are for x86-64 Linux')
    if args.output.exists():
        parser.error(f'{args.output} exists')
    if args.kova:
        builds.KOVA = args.kova.resolve()
        if builds.KOVA.name != 'kova' or not builds.KOVA.is_file():
            parser.error(f'--kova: no kova at {args.kova}')
    elif set(SUITES).intersection(n for names in selected.values() for n in names):
        parser.error('--kova is required to measure kmark, kjq or kvt')
    if args.apps:
        builds.APPS = args.apps.resolve()
    os.sched_setaffinity(0, sorted(os.sched_getaffinity(0))[:4])
    CACHE.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=CACHE) as tmp:
        work = Path(tmp)
        checked = {}
        for suite, names in selected.items():
            programs = {}
            screens = None
            if suite == 'kvt':
                key = screen_key(work)
                screens = None if fresh.intersection(names) else saved_screens(args.peers, key)
                if screens:
                    print('kvt: reusing terminal votes', flush=True)
                    names = [n for n in names if n in KOVA_LANES]
            for name in names:
                builds.prepare(work, name)
                programs[name], _ = builds.build(work, name)
            with one_cpu():
                if suite == 'kvt':
                    cases, checks = terminal_checks(work, programs, screens)
                    checks['kvt']['screen_key'] = key
                else:
                    cases, checks = CHECK[suite](work, programs)
            if args.check:
                check_regressions(checks)
            if args.peers:
                programs = {n: cmd for n, cmd in programs.items() if n in KOVA_LANES or n in fresh}
            checked[suite] = programs, cases, checks
        args.output.mkdir(parents=True)
        if args.check:
            save(args.output / 'checks.json', {suite: checks for suite, (_, _, checks) in checked.items()})
        else:
            publish(args.output, work, checked, 1 if args.rough else 3, args.peers)


if __name__ == '__main__':
    main()
