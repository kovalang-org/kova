#!/usr/bin/env python3
"""Fail when a release checks a correct program with over 1% more instructions than the last one did.

    python3 tools/release/speed.py ARCHIVE LAST_ARCHIVE

Both archives are for this machine's platform. Each release's `kova` checks the programs that
tools/incremental/record_cost.py measures, with empty caches, under valgrind: it counts instructions the same on
every machine, also on a hosted runner, which has no counters of its own.
"""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path[:0] = [str(ROOT / 'tools/incremental'), str(ROOT / 'tools/release')]
import cases  # noqa: E402
import record_cost  # noqa: E402


def count(kova, package):
    """Millions of instructions of a check, or None if `kova` refuses the program."""
    with tempfile.TemporaryDirectory(dir=package.parent) as work:
        env = {k: v for k, v in os.environ.items() if not k.startswith('KOVA_')}
        env |= {'XDG_CACHE_HOME': work, 'KOVA_INTERNAL_REUSE': 'off'}
        log = Path(work) / 'log'
        ran = subprocess.run(['valgrind', '--tool=cachegrind', '--cache-sim=no', '--cachegrind-out-file=/dev/null',
                              f'--log-file={log}', str(kova), 'check', '.'], cwd=package, env=env, stdout=sys.stderr)
        return int(re.search(r'I\s+refs:\s+([\d,]+)', log.read_text())[1].replace(',', '')) / 1e6 if ran.returncode == 0 else None


def judge(name, now, last):
    """What to say of a program, and whether it stops the release."""
    if now is None or last is None:
        return f'release speed: {name}: FAILED, {"this" if now is None else "the last"} release refuses the program', True
    line = f'release speed: {name}: {last:.1f} to {now:.1f} million instructions, {now / last - 1:+.2%}'
    return (f'{line}: FAILED, a check of a correct program got slower', True) if now > last * 1.01 else (line, False)


def main(archives):
    failed = False
    with tempfile.TemporaryDirectory(prefix='kova-release-speed-') as scratch:
        scratch = Path(scratch)
        kovas = [cases.unpack(archive, scratch / name, cases.target_cases.host_target())
                 for name, archive in zip(('now', 'last'), archives, strict=True)]
        for kova in kovas:
            print('release speed:', subprocess.check_output([kova, 'version'], text=True).strip(), flush=True)
        for name in record_cost.CHECK:
            package = scratch / Path(name).name / 'program'
            package.parent.mkdir()
            record_cost.program(name, package)
            line, over = judge(name, *(count(kova, package) for kova in kovas))
            print(line, flush=True)
            failed |= over
    return failed


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
