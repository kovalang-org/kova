#!/usr/bin/env python3
"""The cases on Windows: built and judged on Linux, by the case runner every other target has, and run on a Windows machine.

  tools/windows_cases.py build DIR [--filter=A,B | --sample]       the programs, and windows_run.py, in the new folder DIR
  tools/windows_cases.py judge RESULTS [the same]       judge what windows_run.py wrote
  tools/windows_cases.py vm VM [the same]               all of it, with a Windows VM of this machine

Use `--target=windows-arm64` on both build and judge for arm64 instead of x86-64.

VM is a command with four of its own: `VM start` boots a clean Windows, or fails while someone else uses it, `VM stop` ends
it, `VM put FILE` copies a file to its user's folder, and `VM sh COMMAND` runs a line of cmd.exe there. That user should be an
ordinary one, not an administrator.

Every case is built three times: for release, with the checking heap, and as a development build, whose panics are held to
the same text but for the traces it adds. A case passes if all three do, subject to the exceptions in tests/targets/<target>.txt
(target_cases.py). Its programs run by way of windows_relay.py, so the case runner goes over the cases once to collect
them all and once more to judge what they did.

The compiler is kova-out/compiler's (dev_compiler.py) or `$KOVA`; what build_windows.py makes is put beside its runtimes.
`gh workflow run tests.yml -f only=windows-arm64` (or `-f only=windows-x86_64`) does the three steps on GitHub's machines (tools/gate/README.md "Windows"),
with `-f tier=full` over every case, else over a sample (`--sample`).
"""

import argparse
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
import time
import zipfile

import pinned
from gzip_fuzz import fuzz as zlib_source
import build_windows
import windows_lane
import target_cases  # also puts tools/gate on the path
from chunks import case_filter, case_rows, select, stage_cases
import case_watch
import written_cases

TOOLS = Path(__file__).resolve().parent
MODES = {'release': [], 'development': ['--development'], 'checking heap': ['--heap']}
SECONDS = 60  # that one run has there: enough for a slow machine that runs others beside it
# For a VM that has none.
PYTHON = 'https://www.python.org/ftp/python/3.13.11/python-3.13.11-embed-amd64.zip'
PYTHON_SHA256 = '1ec066fb61ba5e8c73e29e048cd07c26850f74585e3a116005135b31b8004890'


def libraries(store, env):
    """Static MinGW libraries for the cases with needs.txt. Leave the installed toolchain alone."""
    cache = Path.home() / '.cache/kova/llvm-mingw'
    kit = store / 'libraries'
    kit.mkdir()
    with tarfile.open(pinned.fetch(zlib_source.URL, zlib_source.SHA256, cache / f'zlib-{zlib_source.VERSION}.tar.gz')) as tar:
        tar.extractall(store, filter='data')
    sqlite = 'sqlite-amalgamation-3500400'
    digest = '1d3049dd0f830a025a53105fc79fd2ab9431aea99e137809d064d8ee8356b032'
    with zipfile.ZipFile(pinned.fetch(f'https://www.sqlite.org/2025/{sqlite}.zip', digest, cache / f'{sqlite}.zip')) as archive:
        archive.extractall(store)
    cc = Path(env['CC'])
    for lib, source, headers in [('z', store / f'zlib-{zlib_source.VERSION}', ['zlib.h', 'zconf.h']),
                                 ('sqlite3', store / sqlite, ['sqlite3.h'])]:
        for header in headers:
            shutil.copy(source / header, kit)
        files = sorted(source.glob('*.c')) if lib == 'z' else [source / 'sqlite3.c']
        subprocess.run([cc, '-c', *(file.name for file in files)], cwd=source, check=True)
        subprocess.run([cc.with_name('llvm-ar'), 'rcs', kit / f'lib{lib}.a', *sorted(source.glob('*.o'))], check=True)
    env['CC'] += f' -I{kit}'
    env['LIBRARY_PATH'] = str(kit)


def passes(compiler, what, store, names):
    """The case runner's rows for each mode, its programs run by windows_relay.py's `what`."""
    # What the runner itself is given is no part of a program's run.
    kova, env, target = compiler.kova, compiler.env, compiler.target.name
    (store / 'environment').write_text(json.dumps(env))
    env = dict(env, KOVA_INTERNAL_RUNNER=f'{sys.executable} {TOOLS / "windows_relay.py"} {what} {store}')
    with tempfile.TemporaryDirectory(prefix='kova-windows-') as scratch:
        # Outside the checkout, whose root is a package: a case with no manifest of its own would find that one.
        cases, staged = Path(scratch) / 'cases', target_cases.case_paths()
        stage_cases(staged, cases, sorted(names))
        for mode, flags in MODES.items():
            report = Path(scratch) / 'report.jsonl'
            report.unlink(missing_ok=True)
            print(f'{target}: {what}: {mode}', flush=True)
            ran = subprocess.run([*target_cases.DELEGATED, sys.executable, '-B', TOOLS / 'gate/check_cases.py', kova, cases,
                                  '--mode=written-static', f'--target={target}', *flags, *(['--unjudged'] if what == 'note' else []),
                                  f'--jobs={os.cpu_count()}', f'--report={report}'], env=env)
            if ran.returncode not in (0, 1) or not report.is_file():
                sys.exit(f'the case runner stopped (exit {ran.returncode})')
            rows = case_rows(report, names)
            for name, row in rows.items():
                cpu = row['timing']['cpu_us']
                if cpu >= case_watch.CPU_US // 2:
                    print(f'{target}: {what}: {mode}: {name}: {cpu / 1e6:.2f} CPU seconds', flush=True)
            yield rows


def note(kova, store, out, names):
    """Build everything, and leave in `out` what Windows needs to run it."""
    for part in ('programs', 'folders', 'noted'):
        (store / part).mkdir(parents=True)
    for _ in passes(kova, 'note', store, names):
        pass
    runs = {path.name: dict(json.loads(path.read_text()), seconds=SECONDS) for path in sorted((store / 'noted').iterdir())}
    if not runs:
        sys.exit('no programs to run on Windows')
    shutil.move(store / 'programs', out)
    shutil.move(store / 'folders', out)
    (out / 'runs.json').write_text(json.dumps(dict(at_once=None, runs=runs), indent=1))
    shutil.copy(TOOLS / 'windows_run.py', out)


def worse(rows):
    """One row for a case's rows."""
    worst = max(rows, key=lambda row: ('not-run', 'pass', 'decline', 'fail').index(row['status'])).copy()
    if worst['status'] == 'decline':
        worst['blockers'] = [b for row in rows if row['status'] == 'decline' for b in target_cases.blockers(row)]
    return worst


def answers(results, store):
    """Only a complete batch can give a verdict, even for cases allowed to fail."""
    (store / 'results').mkdir()
    (store / 'missing').mkdir()
    lines = results.read_text().splitlines()
    if not lines:
        sys.exit('no Windows results')
    notes, missing, taken = {}, set(), set()
    for line in lines:
        result = json.loads(line)
        name, case = result['name'], result['case']
        if not re.fullmatch('[0-9a-f]{40}', name) or result['count'] != len(lines):
            sys.exit(f'{case}: invalid or incomplete Windows results ({len(lines)} of {result["count"]})')
        with (store / 'results' / name).open('x') as file:
            file.write(line)
        for note in result['notes']:
            print(f'{case}: {name}: {note}')
            if note == 'not started: Windows error 2':
                missing.add((case, result['program']))
                continue
            notes.setdefault(case, set()).add(note)
            if note == f'taken by Defender: {case}':
                taken.add((case, result['program']))
    # A file can disappear between tests after Windows reports it infected.
    if missing - taken:
        sys.exit(f'missing Windows programs: {sorted(missing - taken)}')
    return notes


def judge(kova, store, results, names, sampled):
    target = kova.target.name
    notes = answers(results, store)
    modes = list(passes(kova, 'answer', store, names))
    if len(modes) != len(MODES):
        sys.exit(f'{target}: expected {len(MODES)} case reports, got {len(modes)}')
    rows = {name: worse([mode[name] for mode in modes]) for name in modes[0]}
    exceptions = target_cases.read_exceptions(target)
    failing = exceptions.failing | exceptions.either
    problems = [f'{path.read_text()}: no Windows result for {path.name}' for path in (store / 'missing').iterdir()]
    paths = target_cases.case_paths()
    for name, row in rows.items():
        # A pass in one mode cannot cover a lost run in another. Development omits release-only actions.
        if row['status'] != 'not-run':
            for label, mode in zip(MODES, modes):
                if mode[name]['status'] == 'not-run' and (label != 'development' or
                        written_cases.runnable(paths[name], target, native=False, development=True)):
                    problems.append(f'{name}: nothing ran in {label}')
        # A Defender exception admits only that refusal, and only for the development build.
        reasons = notes.pop(name, set())
        if reasons:
            row.update(status='fail', first_blocker='; '.join(sorted(reasons)))
        taken = f'taken by Defender: {name}'
        if failing.get(name, '').startswith('Defender '):
            others = (mode[name]['status'] for label, mode in zip(MODES, modes) if label != 'development')
            if row['status'] != 'pass' and (reasons != {taken} or any(status != 'pass' for status in others)):
                problems.append(f'{name}: only a development build taken by Defender is expected')
        elif taken in reasons:
            problems.append(taken)
    if notes:
        sys.exit(f'unexpected Windows results: {sorted(notes)}')
    for problem in problems:
        print(f'FAIL {problem}')
    # Why each case that doesn't pass doesn't: what the compiler says, or the listed exception.
    for name, row in sorted(rows.items()):
        if row['status'] == 'decline':
            print(f'not yet {name}: {row["first_blocker"]}')
        elif row['status'] == 'fail' and name in failing:
            print(f'known failure {name}: {failing[name]}')
    report = store / 'report.jsonl'
    report.write_text(''.join(json.dumps(row) + '\n' for row in rows.values()))
    return target_cases.check(target, report, scope=names, sampled=sampled, out=sys.stdout) or int(bool(problems))


def on_vm(command, folder, results, *, script='windows_run.py'):
    """Run what is in `folder` on the VM of `command`, and bring back the results."""
    def vm(*words, **options):
        return subprocess.run([*shlex.split(command), *words], check=True, **options)

    def unpack(archive, into):
        vm('put', archive)
        vm('sh', f'mkdir {into} && tar -xf {archive.name} -C {into}')

    python = folder.with_name('python.zip')
    pinned.fetch(PYTHON, PYTHON_SHA256, python)
    archive = Path(shutil.make_archive(folder, 'zip', folder))
    for left in range(60, -1, -1):  # it may be on for someone else
        try:
            vm('start')
            break
        except subprocess.CalledProcessError:
            if not left:
                raise
            time.sleep(30)
    try:
        unpack(python, 'python')
        unpack(archive, 'cases')
        vm('sh', f'python\\python.exe cases\\{script} cases results.jsonl')
        with open(results, 'wb') as out:
            vm('sh', 'type results.jsonl', stdout=out)
    finally:
        vm('stop')


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest='command', required=True)
    for name in ('build', 'judge', 'vm'):
        command = commands.add_parser(name)
        if name == 'vm':
            command.set_defaults(target=build_windows.DEFAULT.name)
            command.add_argument('command_of_vm', metavar='VM', help='what its commands start with')
        else:
            command.add_argument('path', type=Path)
            command.add_argument('--target', choices=build_windows.TARGETS, default=build_windows.DEFAULT.name)
        which = command.add_mutually_exclusive_group()
        which.add_argument('--filter', help='the cases, as the case runner takes them')
        which.add_argument('--sample', action='store_true', help='a few runnable cases of each subject (target_cases.py)')
        which.add_argument('--shard', type=int, choices=range(1, 5), help='one of four slices of the sorted case names')
    args = parser.parse_args()
    paths = target_cases.case_paths()
    if args.shard:
        names = sorted(paths)[args.shard - 1::4]
    elif args.sample:
        names = target_cases.pass_sample(target_cases.PASSES[args.target], paths)
    else:
        names = select(paths, case_filter(args.filter.split(','), paths)) if args.filter else paths.keys()
    with tempfile.TemporaryDirectory(prefix='kova-windows-') as store:
        store = Path(store)
        # A private copy: neither overwrite an installed runtime nor change another lane's target list.
        kova = windows_lane.Kova(store, target_cases.DEV_COMPILER, target=build_windows.TARGETS[args.target])
        libraries(store, kova.env)
        if args.command == 'build':
            return note(kova, store, args.path, names)
        results = args.path if args.command == 'judge' else store / 'results.jsonl'
        if args.command == 'vm':
            note(kova, store, store / 'cases', names)
            on_vm(args.command_of_vm, store / 'cases', results)
        return judge(kova, store, results, names, args.sample)


if __name__ == '__main__':
    sys.exit(main())
