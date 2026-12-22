#!/usr/bin/env python3
"""Run every case's checks and compare the reviewed ones with their recorded results (x86-64 Linux)."""

import argparse
from collections import Counter
import csv
from dataclasses import dataclass
import json
import os
from pathlib import Path
import re
import subprocess
import sys

import oracle
from routing import command_ratchet

X86_LINUX = sys.platform == 'linux' and os.uname().machine == 'x86_64'
VERDICTS = ('equal', 'unhandled')
BOOTSTRAP_STD = ('KOVA_SELFHOST_STD_SOURCE', 'KOVA_SELFHOST_STD_PREFIX')
BOOTSTRAP_PATHS = (*BOOTSTRAP_STD, 'KOVA_SELFHOST_RUNTIME_BIN')
BOOTSTRAP_ID = 'KOVA_SELFHOST_RUNTIME_ID'
ERROR = re.compile(rb'(?:[^\n]+:\d+:\d+: )?error\[([\w-]+)\]: ([^\r\n]+)')
REFUSAL = re.compile(rb'^(?:unhandled:|(?:[^\n]+:\d+:\d+: )?error\[unhandled\])', re.MULTILINE)
CRASH = re.compile(rb'^(?:thread \d+ )?panic:|^Aborted(?: \(core dumped\))?$|this is a bug in kova: please report',
                   re.MULTILINE)


@dataclass
class Action:
    argv: list
    fields: dict
    skip: str = ''
    trace: Path | None = None


def actions(path, lane_root=None):
    """The case's checks. Keys are command, fixture label, occurrence (for repeated format passes)."""
    found = oracle.trace_actions(path)
    if found is None or (path / 'complete').read_bytes() != str(len(found)).encode():
        raise ValueError('missing or incomplete action trace')
    if lane_root:
        prefix = os.fsencode(lane_root) + b'/'
        # A worker's slot depends on the case selection. Neither it nor the
        # disposable comparison root is part of a compiler action's spelling.
        worker = re.compile(re.escape(prefix) + rb'active/tmpdir/cases/cases-\d+/')

    def portable(data):
        return worker.sub(b'<case-work>/', data).replace(prefix, b'<case-lane>/') if lane_root else data

    seen = Counter()
    result = {}
    for action in found:
        argv = json.loads((action / 'argv').read_bytes())
        if not isinstance(argv, list) or not all(isinstance(arg, str) for arg in argv):
            raise ValueError('expected argv array of strings')
        argv = [os.fsdecode(portable(os.fsencode(arg))) for arg in argv]
        if argv[:1] != ['<kova>'] or len(argv) < 2:
            raise ValueError('not a compiler action')
        if argv[1] != 'check':  # Noted by the trace, not run.
            continue
        label = (action / 'label').read_text()
        key = (argv[1], label)
        seen[key] += 1
        skip_file = action / 'skip'
        skip = skip_file.read_text() if skip_file.exists() else ''
        fields = {}
        if not skip:
            fields = {stream: portable((action / stream).read_bytes()) for stream in ('exit', 'stdout', 'stderr')}
        result[(*key, seen[key])] = Action(argv, fields, skip, action)
    return result


def unhandled(fields):
    if fields['exit'] == b'3':
        # Thin check refuses the whole attempt, with no result on stdout.
        if fields['stdout']:
            return ''
        line = fields['stderr'].removesuffix(b'\n')
        reason, _, site = line.removeprefix(b'unhandled: ').rpartition(b' at ')
        if line.startswith(b'unhandled: ') and not (b'\n' in line or b'\r' in line) and reason.strip() and site.strip():
            return reason.decode(errors='replace')
        return ''
    if fields['exit'] not in (b'1', b'125'):
        return ''
    for stream in ('stderr', 'stdout'):
        for line in fields[stream].splitlines():
            if match := ERROR.fullmatch(line):
                return match[2].decode(errors='replace') if match[1] == b'unhandled' else ''
    return ''


def checked_rows(data):
    # Cache admission and its random containment sample aren't checked output.
    if not data.startswith(b'checked-bodies\t3\n'):
        raise ValueError('missing checked-bodies version 3 header')
    if not data.endswith(b'\n'):
        raise ValueError('truncated checked-body receipt')
    return b''.join(line for line in data.splitlines(keepends=True) if not line.startswith((b'world\t', b'cache\t')))


def missing_rows(data):
    return re.fullmatch(rb'receipt unhandled: [\w./-]+:[\w.]+\n', data)


# The recorded second check replays a summary. The compiler's unchanged_job() deliberately
# excludes bodies that create types: replay cannot restore the new array type.
# Pin both complete observations; even convergence needs a new review.
WARM_ARRAY = ('absent', 'memory/dev_array_init_stack', 'check', 'format check', 2)


def warm_array_pin(side):
    return Path(__file__).with_name(f'dev_array_init_stack.{side}.tsv').read_bytes()


def table(rows, key, title):
    counts = {}
    for row in rows:
        count = counts.setdefault(key(row), Counter())
        count[row[5]] += 1
        count['exit and streams equal'] += row[8]
    columns = ('exit and streams equal', *VERDICTS)
    return [f'| {title} | ' + ' | '.join(columns) + ' |', '|' + '---|' * (len(columns) + 1),
            *(f'| {group} | ' + ' | '.join(str(count[v]) for v in columns) + ' |'
              for group, count in sorted(counts.items()))]


def write_reports(output, rows, elapsed):
    with output.with_suffix('.tsv').open('w', encoding='utf-8', newline='') as f:
        writer = csv.writer(f, delimiter='\t', lineterminator='\n')
        writer.writerow(('sidecars', 'case', 'command', 'fixture', 'occurrence', 'verdict', 'stream', 'detail',
                         'streams_equal'))
        writer.writerows(rows)
    text = ['# Command comparison', '', f'Wall time: {elapsed:.1f} s.']
    for lane in dict.fromkeys(row[0] for row in rows):
        selected = [row for row in rows if row[0] == lane]
        cases = {row[1] for row in selected}
        changed = {row[1] for row in selected if not row[8]}
        incomplete = {row[1] for row in selected if row[5] != 'equal'}
        text += ['', f'## Std sidecars: {lane}', '',
                 '| Every action | exit and streams equal | equal |', '|---|---|---|',
                 f'| Cases | {len(cases - changed)}/{len(cases)} cases | {len(cases - incomplete)}/{len(cases)} cases |', '',
                 *table(selected, lambda row: row[2], 'Command'), '',
                 *table(selected, lambda row: row[1].split('/')[0], 'Case directory')]
        reasons = Counter(row[7] for row in selected if row[5] == 'unhandled')
        if reasons:
            text += ['', 'Top unhandled reasons:', '',
                     *(f'- {n}: {reason}' for reason, n in sorted(reasons.items(), key=lambda r: (-r[1], r[0]))[:15])]
    output.write_text('\n'.join(text) + '\n', encoding='utf-8')


def ratchet_failures(entries, rows):
    by_key = {row[1:5]: row[5:8] for row in rows}
    for key in sorted(entries):
        verdict, stream, detail = by_key.get(key, ('missing', '', 'no action receipt'))
        # This ratchet pins command behavior, not recorder availability. A
        # rows gap requires all command fields to agree; changed rows fail.
        if verdict != 'equal' and (verdict, stream) != ('unhandled', 'rows'):
            yield f'{key}: {verdict}: {stream} {detail}'


def check_health(fields, inventory=None):
    status = fields['exit']
    output = (fields['stdout'], fields['stderr'])
    if not status.isdigit() or int(status) >= 128 or any(CRASH.search(stream) for stream in output):
        return f'check crashed (exit {status.decode(errors="replace")}): {output[1][:480]!r}'
    if status not in (b'0', b'1', b'2', b'3', b'125'):
        return f'unexpected check exit {status.decode()}'
    if inventory:
        try:
            ended = inventory(fields).ended
        except ValueError as error:
            return str(error)
        if not ended:
            return 'check did not finish its inventory'
        return ''
    if (status in (b'3', b'125') or any(REFUSAL.search(stream) for stream in output)) and not unhandled(fields):
        return f'malformed check refusal (exit {status.decode()}): {output[1][:480]!r}'
    return ''


def bootstrap_inputs():
    candidate_inputs = {key: str(Path(os.environ[key]).resolve(strict=True)) for key in BOOTSTRAP_PATHS if key in os.environ}
    if BOOTSTRAP_ID in os.environ:
        candidate_inputs[BOOTSTRAP_ID] = os.environ[BOOTSTRAP_ID]
    return candidate_inputs


def case_paths(pattern):
    return sorted(p for p in oracle.CASES.glob('*/*') if p.is_dir() and pattern in p.relative_to(oracle.CASES).as_posix())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('candidate', type=Path)
    parser.add_argument('--jobs', type=int, choices=(1, 2, 3), default=3)
    parser.add_argument('--output', type=Path, help='scoreboard Markdown path (TSV next to it)')
    parser.add_argument('--scratch', type=Path, default=Path('/var/tmp'))
    parser.add_argument('--delegated', action='store_true', help=argparse.SUPPRESS)
    args = parser.parse_args()
    ratchet = command_ratchet(oracle.ROOT)
    if not X86_LINUX or not ratchet or any(key[1] != 'check' for key in ratchet):
        parser.error('needs x86-64 Linux and reviewed rows of checks alone')
    if args.output and args.output.suffix != '.md':
        parser.error('--output must end in .md')
    args.candidate = args.candidate.resolve(strict=True)
    health_paths = case_paths('')
    selected = {key[0] for key in ratchet}
    paths = [p for p in health_paths if p.relative_to(oracle.CASES).as_posix() in selected]
    if len(paths) != len(selected):
        parser.error('the reviewed rows name a case that does not exist')
    if len(health_paths) != len({p.name for p in health_paths}):
        parser.error('case names must be unique')
    if not args.delegated and not os.environ.get('KOVA_HEAVY_TOKEN'):
        sys.path.insert(0, str(oracle.ROOT / 'tools'))
        from shared_host import SHARED_HOST
        if prefix := oracle.queue('cases', SHARED_HOST):
            return subprocess.call([*prefix, sys.executable, '-B', __file__, *sys.argv[1:], '--delegated'])
    from check_qualification import qualify
    rows, elapsed = qualify(args, paths, health_paths)
    if args.output:
        write_reports(args.output, rows, elapsed)
    totals = Counter(row[5] for row in rows)
    print(f'command comparison: {len(paths)} cases, {", ".join(f"{totals[v]} {v}" for v in VERDICTS)}; {elapsed:.1f} s')
    failures = list(ratchet_failures(ratchet, rows))
    print(f'command ratchet: {len(ratchet)} keys, {len(failures)} failures')
    for failure in failures:
        print(f'FAIL {failure}', file=sys.stderr)
    return int(bool(failures))


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f'cases_runner: {error}')
