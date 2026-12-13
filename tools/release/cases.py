#!/usr/bin/env python3
"""Run the cases with a release archive's `kova`, on a machine of its platform.

    python3 tools/release/cases.py ARCHIVE [--filter=A,B] [--jobs N]

The release workflow runs this on each platform's runner after tools/release/check.sh, before it publishes. The
tiers test a ReleaseSafe compiler that also verifies its lowered code; an archive holds a ReleaseFast one
(archive.py's OPTIMIZE) and its development std packs, built on that platform. Every case's expected output came from a
correct compiler, so a case that passes in the tiers and fails here is the released compiler's own: miscompiled by
the optimiser, or undefined behaviour that the safety checks would have stopped.

It unpacks ARCHIVE, builds the case runner from this checkout (`zig build cases-runner`, with the Zig on the PATH)
and runs, on all the machine's CPUs (on Linux in a delegated cgroup scope, as the tiers' case lanes do; on a runner
tools/gate/workflow.py's setup makes one possible), the pass the tiers judge on this platform:

- x86-64 Linux: the ordinary pass of every case, judged as `main`'s case lanes judge it: each case passes, or doesn't
  run because its `needs.txt` names other targets.
- arm64 Linux and macOS: the first pass of the platform's target lane (tools/target_cases.py's NATIVE), judged
  against its ratchet as the lane judges it; new passes are noted, not failed.

Then it prints the pass's wall and CPU time. `--filter` runs only the cases whose name contains one of its words.
"""

import argparse
import os
from pathlib import Path
import resource
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / 'tools'), str(ROOT / 'tools/gate')]
import target_cases  # noqa: E402
from chunks import check_rows  # noqa: E402
import verdicts  # noqa: E402


def children_cpu():
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def run(argv):
    """Run `argv`, printing its output as it comes; its exit status and output lines."""
    lines = []
    with subprocess.Popen(argv, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                          errors='replace') as child:
        for line in child.stdout:
            sys.stdout.write(line)
            lines.append(line.rstrip('\n'))
    return child.returncode, lines


def judge_ordinary(status, lines, report, names):
    """Why the ordinary pass of `names` failed, as `main`'s case lanes judge it: none when every case passed or didn't
    run by its `needs.txt` (a skip for a prerequisite this machine lacks fails)."""
    problems = [] if status == 0 else [f'the case runner exited {status}']
    try:
        rows = target_cases.read_rows(report)
    except (OSError, target_cases.CutReport) as e:
        return problems + [str(e)]
    problems += [f'{name}: no row in the report' for name in sorted(names - rows.keys())]
    return problems + check_rows(rows, None, verdicts.target_skips(lines))


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument('archive', type=Path)
    p.add_argument('--filter', type=target_cases.filter_words, metavar='A,B')
    p.add_argument('--jobs', type=int, default=os.cpu_count() or 1)
    args = p.parse_args()
    platform = target_cases.host_target()
    native = target_cases.NATIVE.get(platform)
    if native is None and platform != 'linux-x86_64':
        p.error(f'no case pass for {platform}')
    case_pass = native.passes[0] if native else None
    names = target_cases.corpus()
    if args.filter:
        names = {name for name in names if any(word in name for word in args.filter)}
        if not names:
            p.error('--filter: no case name contains ' + ', '.join(args.filter))

    with tempfile.TemporaryDirectory(prefix='kova-release-cases-') as scratch:
        scratch = Path(scratch)
        subprocess.run(['tar', 'xzf', args.archive.resolve(), '-C', scratch], check=True)
        kova = next(scratch.glob('kova-*/kova'), None)
        if kova is None:
            print(f'FAIL: {args.archive} holds no kova-<platform>/kova')
            return 1
        subprocess.run(['zig', 'build', 'cases-runner', '--prefix', scratch / 'runner', '--summary', 'line'],
                       cwd=ROOT, check=True)
        report = scratch / 'report.jsonl'
        start, cpu = time.monotonic(), children_cpu()
        status, lines = run([*target_cases.DELEGATED, scratch / 'runner/bin/cases', kova, target_cases.CASES,
                             *(case_pass.flags if case_pass else ()),
                             *([f'--filter={",".join(args.filter)}'] if args.filter else []),
                             f'--jobs={args.jobs}', f'--report={report}'])
        wall, cpu = time.monotonic() - start, children_cpu() - cpu
        if case_pass:
            # As the target lane: a failed (1) or declined (125) case is the ratchet's to judge, anything else the
            # runner's.
            failed = int(status not in (0, 1, 125) or not report.is_file())
            if failed:
                print(f'FAIL: the case runner exited {status}' + ('' if report.is_file() else ', with no report'))
            if report.is_file():
                failed |= target_cases.check(case_pass.ratchet, report, new_ok=True,
                                             scope=names if args.filter else None)
        else:
            problems = judge_ordinary(status, lines, report, names)
            for line in problems:
                print(f'FAIL {line}')
            failed = bool(problems)
    print(f'release cases: {platform}: {len(names)} cases, {"FAIL" if failed else "pass"}; '
          f'{wall:.0f} s wall, {cpu:.0f} s CPU, {args.jobs} jobs')
    return int(bool(failed))


if __name__ == '__main__':
    sys.exit(main())
