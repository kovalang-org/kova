#!/usr/bin/env python3
"""Build speed against run speed of three programs and their peers in other languages. Every answer is checked before the
first timer starts."""
import argparse
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import platform
import subprocess as sp
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from common import ROOT, capture, measured  # noqa: E402
from build_vs_run import builds  # noqa: E402
from build_vs_run.builds import CACHE, CONFIGURE, LANES, SOURCES, SUITES, TOOLS, WARM  # noqa: E402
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
               'rust': ['rustc --version', 'cargo --version'], 'kova': ['kova version']}
    result = {}
    for tool in sorted({'cc', *(LANES[n][0] for n in names)}):
        env = builds.environment(tool, work / 'versions')
        result[tool] = [sp.check_output(q.split(), env=env, text=True).splitlines()[0]
                        for q in queries.get(tool, ['zig version'])]
    return result


def receipt(work, names, repeats):
    data = dict(started=datetime.now(timezone.utc).isoformat(), kernel=platform.release(),
                cpu=next(s.split(':', 1)[1].strip() for s in Path('/proc/cpuinfo').read_text().splitlines()
                         if s.startswith('model name')), affinity=sorted(os.sched_getaffinity(0)),
                memory=Path('/proc/meminfo').read_text().splitlines()[0], system=platform.freedesktop_os_release(),
                commit=capture('git', '-C', ROOT, 'rev-parse', 'HEAD'),
                dirty=bool(capture('git', '-C', ROOT, 'diff', 'HEAD', '--name-only')),
                sources=SOURCES, tools=TOOLS, versions=versions(work, names), warm=WARM,
                repeats=repeats, rough=repeats == 1,
                commands={n: dict(configure=CONFIGURE.get(n), build=LANES[n][1]) for n in names})
    if 'kova' in data['versions']:
        data['kova_sha256'] = digest(builds.KOVA)
    return data


def label(data):
    """What the chart's reader needs to know of the run: its date, repeats and toolchains."""
    toolchains = ', '.join(f'{LANGUAGE[tool]} {TOOLS[tool][0]}' if tool in TOOLS else lines[0]
                           for tool, lines in data['versions'].items())
    return (f"{data['started'][:10]}, {'rough, one repeat' if data['rough'] else 'median of three repeats'}. "
            f'{toolchains}. Cold release build and release runs. x = C wall time / program wall time. '
            'run_limited marks a 120 s cap.')


def save(path, data):
    path.write_text(json.dumps(data, indent=2, default=str) + '\n')


def publish(out, work, checked, repeats):
    data = receipt(work, [name for programs, _, _ in checked.values() for name in programs], repeats)
    save(out / 'machine.json', data)
    release = {'_': label(data)}
    for suite, (programs, cases, checks) in checked.items():
        # Paths in the receipt are relative to the reproducible input trees, never the host.
        inputs = json.dumps({k: c._asdict() for k, c in cases.items()}, default=str)
        inputs = inputs.replace(str(work), '$WORK').replace(str(CACHE), '$CACHE')
        for rows, host in measure(work, suite, programs, cases, checks, repeats):
            for name, cmd in programs.items():
                rows[name].update(command=[LANES[name][2], *cmd[1:]], sha256=digest(cmd[0]))
            save(out / f'{suite}.json', dict(rough=repeats == 1, cases=json.loads(inputs), host=host, programs=rows))
        release[suite] = chart(suite, rows)
    save(out / 'release.json', release)
    print(out / 'release.json')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('output', type=Path, help='directory for the results; must not exist')
    parser.add_argument('--kova', type=measured, help='the kova to measure, built as released (tools/kova_at.py --release-exact)')
    parser.add_argument('--apps', type=Path, help='directory with Git checkouts of kmark, kjq and kvt to build instead '
                        'of fetching them; the revisions stay those of sources.json')
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--check', action='store_true', help='only build and compare outputs')
    mode.add_argument('--rough', action='store_true', help='one repeat instead of three')
    parser.add_argument('--only', nargs='+', metavar='NAME', choices=sorted(set(GROUPS) | set(LANES)),
                        help='suites (commonmark, jq, terminal) or implementations')
    args = parser.parse_args()
    selected = select(args.only, args.check)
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
            for name in names:
                builds.prepare(work, name)
                programs[name], _ = builds.build(work, name)
            with one_cpu():
                cases, checks = CHECK[suite](work, programs)
            if args.check:
                check_regressions(checks)
            checked[suite] = programs, cases, checks
        args.output.mkdir(parents=True)
        if args.check:
            save(args.output / 'checks.json', {suite: checks for suite, (_, _, checks) in checked.items()})
        else:
            publish(args.output, work, checked, 1 if args.rough else 3)


if __name__ == '__main__':
    main()
