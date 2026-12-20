#!/usr/bin/env python3
"""Run the cases with a release archive's `kova`, on a machine of its platform.

    python3 tools/release/cases.py ARCHIVE [--filter=A,B] [--jobs N] [--report PATH]

The release workflow runs this on each platform's runner after tools/release/check.sh, before it publishes. The
tiers test a ReleaseSafe compiler that also verifies its lowered code; an archive holds a ReleaseFast one
(archive.py's OPTIMIZE) and its development std packs, built on that platform. Every case's expected output came from a
correct compiler, so a case that passes in the tiers and fails here is the released compiler's own: miscompiled by
the optimiser, or undefined behaviour that the safety checks would have stopped.

It unpacks ARCHIVE and runs on all the machine's CPUs (on Linux in a delegated cgroup scope, as the tiers' case
lanes do; tools/gate/workflow.py's archive-setup prepares the runner):

- x86-64 Linux: the Python runner's ordinary pass of every case, judged as `main`'s case lanes judge it: each
  case passes, or doesn't run because its `needs.txt` names other targets.
- arm64: run the first pass of the platform's target lane with Python on Linux and a Zig runner on macOS
  (tools/target_cases.py's NATIVE), judged against its ratchet; new passes are noted, not failed.

Then it prints the pass's wall and CPU time. `--filter` runs only the cases whose name contains one of its words.
"""

import argparse
import hashlib
import os
from pathlib import Path
import resource
import subprocess
import sys
import tarfile
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / 'tools'), str(ROOT / 'tools/gate')]
import target_cases  # noqa: E402
import chunks  # noqa: E402
import verdicts  # noqa: E402


def children_cpu():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def run(argv, *, env=None):
    """Run `argv`, printing its output as it comes; its exit status and output lines."""
    lines = []
    with subprocess.Popen(argv, cwd=ROOT, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                          errors='replace') as child:
        for line in child.stdout:
            sys.stdout.write(line)
            lines.append(line.rstrip('\n'))
    return child.returncode, lines


def identity(archive, kova):
    runtime = kova.with_name('kova-runtime')
    if not kova.is_file() or not os.access(kova, os.X_OK) or not (runtime / 'libkova-runtime-dev.so').is_file():
        raise ValueError('expected executable kova and adjacent Linux kova-runtime')
    tree = hashlib.sha256()
    for path in (kova.parent, kova, runtime, *sorted(runtime.rglob('*'))):
        if path.is_symlink():
            raise ValueError(f'unexpected symlink: {path}')
        if path.is_file() and path != kova:
            tree.update(os.fsencode(path.relative_to(runtime)) + b'\0' + bytes.fromhex(verdicts.compiler_digest(path)))
    return (f'archive sha256={verdicts.compiler_digest(archive)} kova sha256={verdicts.compiler_digest(kova)} '
            f'kova-runtime sha256={tree.hexdigest()}')


def unpack(archive, scratch, platform):
    top = f'kova-{platform}'
    with tarfile.open(archive, 'r:gz') as packed:
        for member in packed:
            if not (member.isfile() or member.isdir()) or member.name.split('/')[0] != top:
                raise ValueError(f'unexpected archive member: {member.name}')
            packed.extract(member, scratch, filter='data')
    return scratch / top / 'kova'


def log_runner(runner, identity):
    platform = target_cases.host_target()
    revision = os.environ.get('GITHUB_SHA', 'local')
    print(f'release cases: {platform} revision={revision} runner={runner} {identity}', flush=True)


def linux(archive, kova, scratch, paths, jobs, report, case_pass):
    import check_cases

    before = identity(archive, kova)
    log_runner('python', before)
    # Stage only the selected cases. Judge against the original files, not the worker's copies.
    cases = scratch / 'cases'
    chunks.stage_cases(paths, cases, paths)
    env = {k: v for k, v in os.environ.items() if k != 'KOVA' and not k.startswith('KOVA_')}
    flags = case_pass.flags if case_pass else ('--mode=ordinary',)
    status, lines = run([*target_cases.DELEGATED, sys.executable, chunks.PYTHON_RUNNER, kova, cases,
                         *flags, f'--jobs={jobs}', f'--report={report}'], env=env)
    problems = check_cases.validate(report, paths, lines, mode='written-static' if case_pass else 'ordinary',
                                    target=case_pass.ratchet if case_pass else None)
    if status not in ((0, 1, 125) if case_pass else (0,)):
        problems.append(f'the case runner exited {status}')
    if identity(archive, kova) != before:
        problems.append('archive, compiler or runtime changed during cases')
    if not problems and case_pass and target_cases.check(case_pass.ratchet, report, new_ok=True, scope=paths):
        problems.append('native target ratchet failed')
    return problems


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument('archive', type=Path)
    p.add_argument('--filter', type=target_cases.filter_words, metavar='A,B')
    p.add_argument('--jobs', type=int, default=os.cpu_count() or 1)
    p.add_argument('--report', type=Path, metavar='PATH', help='keep the runner’s JSONL at a new path, even on failure')
    args = p.parse_args()
    if args.report and os.path.lexists(args.report):
        p.error(f'--report: {args.report} already exists')
    platform = target_cases.host_target()
    native = target_cases.NATIVE.get(platform)
    if native is None and platform != 'linux-x86_64':
        p.error(f'no case pass for {platform}')
    case_pass = native.passes[0] if native else None
    paths = chunks.case_paths(ROOT)
    names = set(paths)
    if args.filter:
        names = {name for name in names if any(word in name for word in args.filter)}
        if not names:
            p.error('--filter: no case name contains ' + ', '.join(args.filter))

    with tempfile.TemporaryDirectory(prefix='kova-release-cases-') as scratch:
        scratch = Path(scratch)
        report = args.report.absolute() if args.report else scratch / 'report.jsonl'
        if platform == 'macos-arm64':
            log_runner('zig', f'archive sha256={verdicts.compiler_digest(args.archive)}')
            subprocess.run(['tar', 'xzf', args.archive.resolve(), '-C', scratch], check=True)
            kova = next(scratch.glob('kova-*/kova'), None)
            if kova is None:
                print(f'FAIL: {args.archive} holds no kova-<platform>/kova')
                return 1
            subprocess.run(['zig', 'build', 'cases-runner', '--prefix', scratch / 'runner', '--summary', 'line'],
                           cwd=ROOT, check=True)
        else:
            try:
                kova = unpack(args.archive, scratch, platform)
            except (OSError, ValueError, tarfile.TarError) as exc:
                print(f'FAIL: {exc}')
                return 1
        start, cpu = time.monotonic(), children_cpu()
        if platform == 'macos-arm64':
            status, lines = run([*target_cases.DELEGATED, scratch / 'runner/bin/cases', kova, target_cases.CASES,
                                 *case_pass.flags,
                                 *([f'--filter={",".join(args.filter)}'] if args.filter else []),
                                 f'--jobs={args.jobs}', f'--report={report}'])
            # As the target lane: a failed (1) or declined (125) case is the ratchet's to judge, anything else the
            # runner's.
            failed = int(status not in (0, 1, 125) or not report.is_file())
            if failed:
                print(f'FAIL: the case runner exited {status}' + ('' if report.is_file() else ', with no report'))
            if report.is_file():
                # A failed final flush can exit 1 like a failed case. Even a whole-row prefix
                # could hide a new failure beyond the ratchet.
                try:
                    if not report.read_bytes().endswith(b'\n'):
                        raise ValueError('empty or truncated case report')
                    chunks.case_rows(report, names)
                except (OSError, ValueError) as exc:
                    print(f'FAIL: {exc}')
                    failed = 1
                else:
                    failed |= target_cases.check(case_pass.ratchet, report, new_ok=True,
                                                 scope=names if args.filter else None)
        else:
            try:
                selected = {name: paths[name] for name in names}
                problems = linux(args.archive, kova, scratch, selected, args.jobs, report, case_pass)
            except (OSError, ValueError) as exc:
                problems = [str(exc)]
            for line in problems:
                print(f'FAIL {line}')
            failed = bool(problems)
        wall, cpu = time.monotonic() - start, children_cpu() - cpu
    print(f'release cases: {platform}: {len(names)} cases, {"FAIL" if failed else "pass"}; '
          f'{wall:.0f} s wall, {cpu:.0f} s CPU, {args.jobs} jobs')
    return int(bool(failed))


if __name__ == '__main__':
    sys.exit(main())
