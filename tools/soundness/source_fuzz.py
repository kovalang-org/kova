#!/usr/bin/env python3
"""Damaged source files: `kova check` may accept or reject one, but must end by itself.

Each seed takes a file of tests/cases, damages it in one to eight places (words and marks deleted, repeated,
swapped, replaced or taken from another case, or the rest of the file cut off) and checks it alone. Exit 0 or 1
passes. A signal, another exit status, a panic, a message that says kova has a bug, or no end within TIMEOUT
seconds fails.

    source_fuzz.py [--start N] [--count N] [-j N] [--kova PATH] [--out DIR] [--replay FILE]

A failure prints its seed and the command that replays it, and saves the damaged file as OUT/seed-N.test.kova.
A run stops after MAX_FAILURES of them. A seed gives the same file as long as tests/cases and this script are
the same. Exit status: 0 if every seed passed, else 1.
"""

import argparse
from contextlib import closing
from pathlib import Path
import re
import shlex

from driver import Stop, call, execute
from kova_output import PANIC
from fuzz import FILE, KOVA, Random, Scratch, no_core_dumps

CASES = Path(__file__).resolve().parents[2] / 'tests/cases'
TIMEOUT = 20
MAX_FAILURES = 10
# Words, blanks and closed strings stay whole; every other byte is a mark of its own.
TOKEN = re.compile(rb'\w+|\s+|"[^"\n]*"|.', re.S)
REPLACEMENTS = (*b'{ } ( ) < > " ? [ ] .. => . , match fn own in lock 99999999999999999999999'.split(),
                b'\xff\xfe', b'\0', b'\r')
# What kova says of itself where it doesn't end by a signal (src/host/io_failure.kova).
BUG = re.compile(r'crashed, which is a bug|this is a bug in kova')


def sources():
    return sorted(p for p in CASES.rglob('*.kova') if p.is_file() and 200 < p.stat().st_size < 12_000)


def damage(files, seed):
    r = Random(seed)
    tokens = TOKEN.findall(r.pick(files).read_bytes())
    for _ in range(r.pick((1, 1, 2, 3, 8))):
        if not tokens:
            break
        i = r.below(len(tokens))
        match r.below(7):
            case 0:
                del tokens[i:i + r.pick((1, 1, 3, 20))]
            case 1:
                tokens.insert(i, r.pick(tokens))
            case 2:
                j = r.below(len(tokens))
                tokens[i], tokens[j] = tokens[j], tokens[i]
            case 3:
                tokens[i] = r.pick(REPLACEMENTS)
            case 4:
                del tokens[i + 1:]
            case 5:
                other = TOKEN.findall(r.pick(files).read_bytes())
                j = r.below(len(other))
                tokens[i:i] = other[j:j + r.pick((5, 30))]
            case 6:
                tokens[i] = r.pick(tokens)
    return b''.join(tokens)


def fault(rc, output):
    """Why this end of a check is a failure, or ''."""
    if rc is None:
        return 'timeout'
    if rc not in (0, 1):
        return f'signal {-rc}' if rc < 0 else f'exit {rc}'
    if PANIC.search(output):
        return 'panic'
    return 'bug message' if BUG.search(output) else ''


def run(kova, start, count, jobs, out, timeout=TIMEOUT, *, replay=None):
    if replay is None:
        files = sources()
        if not files:
            raise SystemExit(f'source-fuzz: no eligible files in {CASES}')
    stop = Stop(None)
    passed = failed = 0

    def check(seed):
        pkg = scratch.take()
        try:
            source = replay.read_bytes() if replay is not None else damage(files, seed)
            (pkg / FILE).write_bytes(source)
            result = call([kova, 'check', FILE], pkg, scratch.env, timeout, stop)
        finally:
            scratch.give(pkg)
        return result and (seed, source, *result)

    def record(row):
        nonlocal passed, failed
        seed, source, rc, stdout, stderr = row
        output = stdout + '\n' + stderr
        if not (why := fault(rc, output)):
            passed += 1
            return
        failed += 1
        if failed == MAX_FAILURES:
            stop.event.set()
        saved = replay
        if saved is None:
            out.mkdir(parents=True, exist_ok=True)
            saved = out / f'seed-{seed}.test.kova'
            saved.write_bytes(source)  # as written: a check may have formatted its copy
        print(f'FAIL source-fuzz: seed {seed}: {why}: {saved}\n{output[:1500].strip()}\n'
              f'  replay: python3 tools/soundness/source_fuzz.py --start {seed} --count 1 '
              f'--replay {shlex.quote(str(saved.resolve()))} --kova {shlex.quote(str(kova))}', flush=True)

    with closing(Scratch()) as scratch:
        execute(range(start, start + count), jobs, stop, check, record)
    print(f'source-fuzz: seeds {start}..{start + count - 1}: {passed} passed, {failed} failed')
    return passed == count


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--start', type=int, default=0)
    parser.add_argument('--count', type=int, default=1000)
    parser.add_argument('-j', '--jobs', type=int, default=2)
    parser.add_argument('--kova', type=Path, default=KOVA)
    parser.add_argument('--out', type=Path, default=Path('source-fuzz-out'))
    parser.add_argument('--replay', type=Path, help='check a copy of a saved failure instead of generating input')
    args = parser.parse_args()
    if args.replay is not None and args.count != 1:
        parser.error('--replay requires --count 1')
    if args.count < 1:
        parser.error('--count must be positive')
    no_core_dumps()
    return 0 if run(args.kova.resolve(), args.start, args.count, args.jobs, args.out, replay=args.replay) else 1


if __name__ == '__main__':
    raise SystemExit(main())
