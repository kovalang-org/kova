#!/usr/bin/env python3
"""Score the case suite's compiler actions against a reference install."""

import argparse
from collections import Counter
import csv
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

from compare import first_difference
import oracle
from routing import command_ratchet

COMMANDS = ('check', 'build', 'run', 'test')
VERDICTS = ('equal', 'unported', 'differs', 'reference-only skip')
BOOTSTRAP_STD = ('KOVA_SELFHOST_STD_SOURCE', 'KOVA_SELFHOST_STD_PREFIX')
ERROR = re.compile(rb'(?:[^\n]+:\d+:\d+: )?error\[([\w-]+)\]: ([^\r\n]+)')


@dataclass
class Action:
    argv: list
    fields: dict
    skip: str = ''


def actions(path):
    """Keys are command, fixture label, occurrence (for repeated format passes)."""
    found = oracle.trace_actions(path)
    if found is None or (path / 'complete').read_bytes() != str(len(found)).encode():
        raise ValueError('missing or incomplete action trace')
    seen = Counter()
    result = {}
    for action in found:
        argv = json.loads((action / 'argv').read_bytes())
        if len(argv) < 2 or argv[0] != '<kova>' or argv[1] not in COMMANDS:
            raise ValueError('not a compiler action')
        label = (action / 'label').read_text()
        key = (argv[1], label)
        seen[key] += 1
        skip_file = action / 'skip'
        skip = skip_file.read_text() if skip_file.exists() else ''
        fields = {}
        if not skip:
            fields = {stream: (action / stream).read_bytes() for stream in ('exit', 'stdout', 'stderr')}
            fields['stderr'] = oracle.action_stderr(path.name, argv[1], fields['stderr'])
            for name in ('tty', 'redirect'):
                if (action / name).exists():
                    fields[name] = (action / name).read_bytes()
            for sub in ('workspace', 'scratch', 'files') if argv[1] == 'build' else ('workspace', 'scratch'):
                if not (action / sub).is_dir():
                    raise ValueError(f'missing {sub} inventory for {argv[1]}')
                fields.update((f'{sub}/{name}', value) for name, value in oracle.inventory(action / sub))
        result[(*key, seen[key])] = Action(argv, fields, skip)
    return result


def unported(fields):
    if fields['exit'] == b'3':
        # Thin check refuses the whole attempt, with no result on stdout.
        if fields['stdout']:
            return ''
        line = fields['stderr'].removesuffix(b'\n')
        reason, _, site = line.removeprefix(b'unported: ').rpartition(b' at ')
        if line.startswith(b'unported: ') and b'\n' not in line and reason and site:
            return reason.decode(errors='replace')
        return ''
    if fields['exit'] not in (b'1', b'125'):
        return ''
    for stream in ('stderr', 'stdout'):
        for line in fields[stream].splitlines():
            if match := ERROR.fullmatch(line):
                return match[2].decode(errors='replace') if match[1] == b'unported' else ''
    return ''


def classify(reference, candidate, windows):
    if reference is None or candidate is None:
        return 'differs', 'action', 'missing on ' + ('reference' if reference is None else 'candidate')
    if reference.argv != candidate.argv:
        return 'differs', 'argv', first_difference({'argv': repr(reference.argv).encode()},
                                                   {'argv': repr(candidate.argv).encode()})[1]
    if reference.skip:
        if reference.skip == candidate.skip == 'host lacks /dev/full':
            return 'reference-only skip', '', reference.skip
        return 'differs', 'action', f'reference skip: {reference.skip}; candidate: {candidate.skip or "ran"}'
    if candidate.skip:
        if candidate.skip == 'candidate lacks command':
            return 'unported', '', candidate.skip
        return 'differs', 'action', candidate.skip
    stream, delta = first_difference(reference.fields, candidate.fields, windows)
    if not stream:
        return 'equal', '', ''
    if reason := unported(candidate.fields):
        return 'unported', '', reason
    if candidate.argv[1] == 'check' and candidate.fields['exit'] == b'3':
        if output := candidate.fields['stdout']:
            return 'differs', 'stdout', f'partial result with exit 3: {output[:480]!r}'
        stderr = candidate.fields['stderr']
        return 'differs', 'stderr', f'expected a single refusal with exit 3, got {stderr[:480]!r}'
    return 'differs', stream, delta


def compare_cases(paths, artifacts, lane):
    (left, lskip, lw), (right, rskip, rw) = [json.loads((p / 'summary.json').read_text()) for p in artifacts]
    if left.keys() != right.keys() or left.keys() != {p.name for p in paths}:
        raise ValueError('case report does not cover the selected cases on both sides')
    for path in paths:
        name = path.name
        case = path.relative_to(oracle.CASES).as_posix()
        prefix = (lane, case)
        if (left[name] == right[name] == 'not-run' and name in lskip and lskip[name] == rskip.get(name)
                and not any((p / name).exists() for p in artifacts)):
            yield (*prefix, 'case', '', 0, 'reference-only skip', '', lskip[name])
            continue
        try:
            if left[name] != 'pass' or right[name] != 'pass':
                raise ValueError(f'case worker did not finish: reference {left[name]}, candidate {right[name]}')
            a, b = [actions(p / name) for p in artifacts]
        except (OSError, ValueError) as error:
            yield (*prefix, 'case', '', 0, 'differs', 'trace', str(error))
            continue
        if [key for key in a if key in b] != [key for key in b if key in a]:
            # Do not pass ratchet rows from a trace whose preceding actions were reordered.
            yield (*prefix, 'case', '', 0, 'differs', 'action order', 'compiler actions reordered')
            continue
        for key in dict.fromkeys((*a, *b)):
            yield (*prefix, *key, *classify(a.get(key), b.get(key), (lw, rw)))


def table(rows, key, title):
    counts = {}
    for row in rows:
        counts.setdefault(key(row), Counter())[row[5]] += 1
    return [f'| {title} | ' + ' | '.join(VERDICTS) + ' |', '|' + '---|' * 5,
            *(f'| {group} | ' + ' | '.join(str(count[v]) for v in VERDICTS) + ' |'
              for group, count in sorted(counts.items()))]


def write_reports(output, rows, elapsed):
    with output.with_suffix('.tsv').open('w', encoding='utf-8', newline='') as f:
        writer = csv.writer(f, delimiter='\t', lineterminator='\n')
        writer.writerow(('sidecars', 'case', 'command', 'fixture', 'occurrence', 'verdict', 'stream', 'detail'))
        writer.writerows(rows)
    text = ['# Command comparison', '', f'Wall time: {elapsed:.1f} s.']
    for lane in dict.fromkeys(row[0] for row in rows):
        selected = [row for row in rows if row[0] == lane]
        cases = {row[1] for row in selected}
        incomplete = {row[1] for row in selected if row[5] != 'equal'}
        text += ['', f'## Std sidecars: {lane}', '',
                 f'{len(cases - incomplete)}/{len(cases)} cases have every action equal.', '',
                 *table(selected, lambda row: row[2], 'Command'), '',
                 *table(selected, lambda row: row[1].split('/')[0], 'Case directory')]
        reasons = Counter(row[7] for row in selected if row[5] == 'unported')
        if reasons:
            text += ['', 'Top unported reasons:', '',
                     *(f'- {n}: {reason}' for reason, n in sorted(reasons.items(), key=lambda r: (-r[1], r[0]))[:15])]
    output.write_text('\n'.join(text) + '\n', encoding='utf-8')


def ratchet_failures(entries, rows):
    by_key = {row[1:5]: row[5:] for row in rows}
    for key in sorted(entries):
        verdict, stream, detail = by_key.get(key, ('missing', '', 'no action receipt'))
        if verdict != 'equal':
            yield f'{key}: {verdict}: {stream} {detail}'


def sweep(args, paths):
    started = time.monotonic()
    rows = []
    # These two explicit bootstrap inputs are not compiler-control overrides. The
    # reference still discovers std from its own install, verified below.
    candidate_std = {key: str(Path(os.environ[key]).resolve(strict=True)) for key in BOOTSTRAP_STD if key in os.environ}
    os.umask(0o022)
    for path in paths:
        oracle.require_local_links(path)
    with tempfile.TemporaryDirectory(prefix='kova-command-', dir=args.scratch) as work:
        base = Path(work).resolve()
        runner = base / 'cases'
        shutil.copy2(args.runner.resolve(strict=True), runner)
        for sidecars in oracle.std_lanes(args.sidecars):
            lane = 'installed' if sidecars else 'absent'
            root = base / lane
            root.mkdir()
            # Verify Zig actually uses the requested std route. Partial compilers do not
            # implement the recorder hooks; their install is staged with the same policy.
            reference = oracle.install(args.reference, root / 'probe-bin', sidecars)
            oracle.check_installed(sidecars, [reference], root)
            shutil.rmtree(reference.parent)
            exe = root / 'active/bin/kova'

            def observe(side, i):
                oracle.install((args.reference, args.candidate)[i], exe.parent, sidecars)
                extra = {'KOVA_CASE_TRACE_COMMANDS': args.candidate_commands if i else ','.join(COMMANDS)}
                if i:
                    extra.update(candidate_std)
                    extra['KOVA_CASE_TRACE_REFERENCE'] = str(root / 'receipts-0')
                print(f'{lane}: {"candidate" if i else "reference"}, {len(paths)} cases ({args.jobs} workers)', flush=True)
                oracle.case_observer(runner, paths, args.jobs, 'command', extra)(side, i)

            list(oracle.pairs((exe, exe), root, observe))
            rows.extend(compare_cases(paths, [root / 'receipts-0', root / 'receipts-1'], lane))
            shutil.rmtree(root)
    return rows, time.monotonic() - started


def case_paths(pattern):
    return sorted(p for p in oracle.CASES.glob('*/*') if p.is_dir() and pattern in p.relative_to(oracle.CASES).as_posix())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reference', type=Path, nargs='?')
    parser.add_argument('candidate', type=Path, nargs='?', default=os.environ.get('KOVA_COMMAND_CANDIDATE'))
    parser.add_argument('--runner', type=Path, default=oracle.ROOT / 'zig-out/bin/cases')
    parser.add_argument('--candidate-commands', default=os.environ.get('KOVA_COMMAND_CANDIDATE_COMMANDS', ','.join(COMMANDS)),
                        help='comma-separated implemented commands')
    parser.add_argument('--sidecars', choices=('absent', 'installed', 'both'), default='absent')
    parser.add_argument('--jobs', type=int, choices=(1, 2, 3), default=3)
    parser.add_argument('--filter', default='', help='substring of a case path')
    parser.add_argument('--output', type=Path, help='scoreboard Markdown path (TSV next to it)')
    parser.add_argument('--scratch', type=Path)
    parser.add_argument('--ratchet', action='store_true', help='require the checked-in actions to stay equal')
    parser.add_argument('--delegated', action='store_true', help=argparse.SUPPRESS)
    args = parser.parse_args()
    ratchet = command_ratchet(oracle.ROOT) if args.ratchet else set()
    if args.ratchet and not ratchet:
        print('command ratchet: empty')
        return 0
    if args.ratchet and (args.filter or args.sidecars != 'absent'):
        parser.error('--ratchet uses exactly its listed cases and no std sidecars')
    if not args.reference or not args.candidate:
        parser.error('reference and candidate compiler paths required (candidate may be set by KOVA_COMMAND_CANDIDATE)')
    if args.output and args.output.suffix != '.md':
        parser.error('--output must end in .md')
    if set(args.candidate_commands.split(',')) - set(COMMANDS):
        parser.error('--candidate-commands must list check, build, run or test')
    args.reference, args.candidate = [p.resolve(strict=True) for p in (args.reference, args.candidate)]
    paths = case_paths(args.filter)
    if ratchet:
        selected = {entry[0] for entry in ratchet}
        paths = [p for p in paths if p.relative_to(oracle.CASES).as_posix() in selected]
        if len(paths) != len(selected):
            parser.error('ratchet names a case that does not exist')
    if not paths or len(paths) != len({p.name for p in paths}):
        parser.error('select at least one case; case names must be unique')
    if not args.delegated and not os.environ.get('KOVA_HEAVY_TOKEN'):
        sys.path.insert(0, str(oracle.ROOT / 'tools'))
        from shared_host import SHARED_HOST
        if prefix := oracle.queue('cases', SHARED_HOST):
            return subprocess.call([*prefix, sys.executable, '-B', __file__, *sys.argv[1:], '--delegated'])
    rows, elapsed = sweep(args, paths)
    if args.output or not args.ratchet:
        write_reports(args.output or Path('cases-scoreboard.md'), rows, elapsed)
    totals = Counter(row[5] for row in rows)
    counts = ', '.join(f'{totals[v]} {v}' for v in VERDICTS)
    print(f'command comparison: {len(paths)} cases, {counts}; {elapsed:.1f} s')
    if args.ratchet:
        failures = list(ratchet_failures(ratchet, rows))
        for failure in failures:
            print(failure, file=sys.stderr)
        return int(bool(failures))
    return int(bool(totals['differs']) or not (totals['equal'] or totals['unported']))


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f'cases_runner: {error}')
