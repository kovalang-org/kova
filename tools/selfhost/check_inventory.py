#!/usr/bin/env python3
"""Inventory thin self-host check refusals using the case runner (no installed std sidecars).

Supply the candidate's bootstrap std source and prefix via KOVA_SELFHOST_STD_SOURCE
and KOVA_SELFHOST_STD_PREFIX. Run through tools/heavy.sh cases on a shared host.
"""

import argparse
from base64 import b64decode, b64encode
from collections import Counter, defaultdict
import csv
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
from typing import NamedTuple

from cases_runner import BOOTSTRAP_STD, REFUSAL, actions, case_paths, check_health
import oracle

MARKER = b'kova-inventory\t'


class Inventory(NamedTuple):
    records: list[tuple[str, str, str]]
    ended: bool
    reached: int | None


def refusal_records(fields):
    """Return refusal records, completion, and body entries (None on older compilers)."""
    records = []
    ended = False
    reached = None
    for line in fields['stderr'].splitlines():
        if not line.startswith(MARKER):
            continue
        kind, site, text = line[len(MARKER):].split(b'\t')
        site, text = (b64decode(part, validate=True).decode() for part in (site, text))
        if ended:
            raise ValueError('record after inventory end')
        if kind == b'end' and not site and text.encode() == fields['exit']:
            ended = True
        elif kind == b'bodies' and not site and reached is None and re.fullmatch(r'[0-9]+', text):
            reached = int(text)
        elif kind in (b'gap', b'unreached') and site and text and reached is None:
            records.append((kind.decode(), site, text))
        else:
            raise ValueError(f'invalid inventory record: {line!r}')
    if not ended:
        records.append(('unreached', 'check action', 'inventory did not finish'))
    elif fields['exit'] == b'3' and not any(kind == 'gap' for kind, _, _ in records):
        raise ValueError('status 3 without an inventory gap')
    return Inventory(records, ended, reached)


def completed(fields):
    """Qualification requires a complete inventory, not a best-effort gap list."""
    result = refusal_records(fields)
    end = MARKER + b'end\t\t' + b64encode(fields['exit']) + b'\n'
    if not result.ended or result.reached is None or not fields['stderr'].endswith(end):
        raise ValueError('check did not finish its inventory')
    # In inventory mode a gap replaces the ordinary exit-3 refusal line.
    if any(kind == 'gap' for kind, _, _ in result.records):
        if fields['exit'] != b'3' or fields['stdout'] or REFUSAL.search(fields['stderr']):
            raise ValueError('partial or inconsistent inventory refusal')
    elif problem := check_health(fields):
        raise ValueError(problem)
    return result


def suggested_lane(reason):
    """Route by the reported form, not the case's subject. Unknown forms go to other."""
    text = reason.lower()
    if text.startswith(('check option ', 'format probe ')) or text in {
        'testdata target routing', 'focused package target', 'package dependency checking',
        'empty package reporting', 'combined package layout and source diagnostics',
        'formatter guard', 'isolated fix replay', 'numeric cast fix verification',
        'front end could not retain a source tree', 'std library reading',
    } or text.startswith('source std library'):
        return 'command-surface'
    if text.startswith(('c header', 'c manifest', 'a c ', 'an exported c ')) or '`c::' in text:
        return 'c'
    if ('admission' in text or 'validation' in text or 'declarations' in text
            or text.startswith(('unused ', 'inserting inferred', 'development reachability',
                                'unresolved name', 'misplaced or duplicate test', 'a test with', 'a constant',
                                'a parameter of a type'))):
        return 'check-admission'
    if 'habit' in text or "another language's" in text:
        if any(word in text for word in ('json.', 'serde.', 'encoding.')):
            return 'habits-data'
        if any(word in text for word in ('http.', 'net.', 'tls.')):
            return 'habits-net'
        return 'habits'
    if any(word in text for word in ('spawn', 'taskgroup', 'mutex', 'channel', 'cancellation')):
        return 'concurrency'
    if text.startswith(('a statement', 'a pattern', 'a starting value', 'a loop', 'an iterator', 'an arm', 'a match')):
        return 'control'
    if any(word in text for word in ('borrow', 'writable', 'pointer type', '`mut` place', 'returned place', 'moving')):
        return 'ownership'
    if any(word in text for word in ('a call', 'a member', 'constructor', 'operand', 'assignment')):
        return 'calls'
    return 'other'


def sweep(args, paths, base):
    runner = base / 'cases'
    shutil.copy2(args.runner, runner)
    std = {name: str(Path(os.environ[name]).resolve(strict=True)) for name in BOOTSTRAP_STD}
    for path in paths:
        oracle.require_local_links(path)
    exe = oracle.install(args.candidate, base / 'compiler', sidecars=False)
    # The runner already captures stderr separately for each invocation. The
    # append destination is that stream, not a shared file across case workers.
    extra = {**std, 'KOVA_CASE_TRACE_COMMANDS': 'check', 'KOVA_SELFHOST_INVENTORY': '/dev/stderr'}
    receipt = base / 'receipt'
    oracle.collect(exe, base, oracle.case_observer(runner, paths, args.jobs, 'command', extra), receipt)
    statuses, skips, _ = json.loads((receipt / 'summary.json').read_text())
    if statuses.keys() != {p.name for p in paths}:
        raise ValueError('case runner did not cover the selected cases')
    cases = {}
    unreached = Counter()
    with_unreached = set()
    checks = finished = 0
    skipped = Counter()
    for path in paths:
        name = path.name
        label = path.relative_to(oracle.CASES).as_posix()
        if statuses[name] == 'not-run' and name in skips:
            skipped[skips[name]] += 1
            continue
        if statuses[name] != 'pass':
            raise ValueError(f'{label}: case worker did not finish: {statuses[name]}')
        for (command, fixture, occurrence), action in actions(receipt / name).items():
            if command != 'check':
                continue
            if action.skip:
                raise ValueError(f'{label} {fixture}: skipped check: {action.skip}')
            reasons = cases.setdefault(label, set())
            checks += 1
            try:
                records, ended, _ = refusal_records(action.fields)
            except ValueError as error:
                raise ValueError(f'{label} {fixture} #{occurrence}: {error}') from error
            finished += ended
            for kind, _, text in records:
                if kind == 'gap':
                    reasons.add(text)
                else:
                    unreached[text] += 1
                    with_unreached.add(label)
        if label not in cases:
            skipped['no check action'] += 1
    if not finished:
        raise ValueError('no completed check inventories: use an inventory-enabled candidate')
    return cases, with_unreached, unreached, checks, skipped


def reason_slug(reason):
    stem = re.sub(r'[^a-z0-9]+', '-', reason.lower()).strip('-')[:52].rstrip('-')
    # Keep the name stable across filtered inventories, even when stems collide.
    return f'{stem or "reason"}-{sha256(reason.encode()).hexdigest()[:12]}'


def write_reports(output, cases, incomplete, unreached, checks, skipped, elapsed, *, cases_dir=None):
    blocked = defaultdict(list)
    for case, reasons in sorted(cases.items()):
        for reason in reasons:
            blocked[reason].append(case)
    single = Counter(next(iter(reasons)) for reasons in cases.values() if len(reasons) == 1)
    sole = Counter(next(iter(reasons)) for case, reasons in cases.items() if len(reasons) == 1 and case not in incomplete)
    histogram = Counter(min(3, len(r)) for r in cases.values())
    rows = [(reason, suggested_lane(reason), len(paths), sole[reason], single[reason])
            for reason, paths in blocked.items()]
    rows.sort(key=lambda row: (-row[2], row[0]))
    headers = ('Reason', 'Suggested lane', 'Cases blocked', 'Sole blocker', 'Only observed reason')
    slugs = {reason: reason_slug(reason) for reason in blocked}
    if cases_dir is not None:
        cases_dir.mkdir(parents=True, exist_ok=True)
        if any(cases_dir.iterdir()):
            raise ValueError('--cases-dir must be empty')
        for reason, paths in blocked.items():
            with (cases_dir / f'{slugs[reason]}.txt').open('x', encoding='utf-8') as file:
                file.write('\n'.join(paths) + '\n')
    with output.with_suffix('.tsv').open('w', encoding='utf-8', newline='') as file:
        writer = csv.writer(file, delimiter='\t', lineterminator='\n')
        writer.writerow((*headers, 'Slug'))
        writer.writerows((*row, slugs[row[0]]) for row in rows)

    def table(items):
        yield '| ' + ' | '.join(headers) + ' |'
        yield '|' + '---|' * len(headers)
        for row in items:
            yield '| ' + ' | '.join(str(cell).replace('|', r'\|') for cell in row) + ' |'

    text = ['# Self-host check refusal inventory', '',
            f'{checks:,} check actions in {len(cases):,} cases (absent std sidecars, {elapsed:.1f} s).',
            f'{len(blocked):,} distinct reasons. Cases with 0 / 1 / 2 / 3+ observed reasons: '
            + ' / '.join(f'{histogram[i]:,}' for i in range(4)) + '.',
            f'{unreached.total():,} unreached remainder records across {len(incomplete):,} cases.', '',
            'Repeated actions and locations count once per case and reason; unreached records count every occurrence.',
            'Sole blocker means exactly one reason and no unreached records across the case’s check actions.',
            'Only observed reason includes incomplete cases. Neither column measures output parity.',
            'Zero observed reasons is not a parity pass.', '']
    if skipped:
        text += ['Skipped cases: ' + '; '.join(f'{n} {why}' for why, n in sorted(skipped.items())) + '.', '']
    confirmed = sorted((row for row in rows if row[3]), key=lambda row: (-row[3], -row[2], row[0]))[:15]
    observed = sorted((row for row in rows if row[4]), key=lambda row: (-row[4], -row[2], row[0]))[:15]
    text += ['## Top 15 by sole-blocker count', '',
             *(table(confirmed) if confirmed else ['No confirmed sole blockers.']), '',
             '## Top 15 by only observed reason', '', *table(observed), '',
             '## All reasons by cases blocked', '', *table(rows), '', '## Unreached remainder', '',
             *(f'- {n:,}: {why}' for why, n in unreached.most_common())]
    output.write_text('\n'.join(text) + '\n', encoding='utf-8')
    print(f'{checks:,} actions, {len(cases):,} cases, {len(blocked):,} reasons, {unreached.total():,} unreached records')


# A body can stop before entry (signature), during checking, or at publication.
# Declaration gaps and work skipped without a refusal are not refused bodies.
BODY_STOPS = {'function body', 'test body', 'function or test body', 'rest of body',
              'C mark and dependent checks', 'body facts'}


def inventory_target(args):
    with tempfile.TemporaryDirectory(prefix='kova-inventory-', dir=args.scratch) as work:
        trace = Path(work).resolve() / 'check.trace'
        result = subprocess.run([args.candidate.resolve(), 'check', args.target],
                                env={**os.environ, 'KOVA_SELFHOST_INVENTORY': str(trace)})
        if result.returncode not in (0, 1, 3):
            raise ValueError(f'{args.target}: check exited {result.returncode}')
        records, ended, reached = refusal_records({'stderr': trace.read_bytes(),
                                                   'exit': str(result.returncode).encode()})
    if not ended:
        raise ValueError(f'{args.target}: incomplete check inventory')
    gaps = Counter()
    bodies = Counter()
    unreached = Counter()
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with args.output.with_suffix('.tsv').open('w', newline='') as out:
        writer = csv.writer(out, delimiter='\t', lineterminator='\n')
        writer.writerow(('Kind', 'Site', 'Reason'))
        for i, (kind, site, reason) in enumerate(records):
            writer.writerow((kind, site, reason))
            if kind == 'gap':
                gaps[reason] += 1
            else:
                unreached[reason] += 1
                # CheckInventory.skip writes the gap and its remainder together.
                if reason in BODY_STOPS:
                    if not i or records[i - 1][:2] != ('gap', site):
                        raise ValueError(f'{site}: body stop without a gap')
                    bodies[records[i - 1][2]] += 1
    lines = [f'# Check inventory: `{args.target}`', '',
             f'{sum(bodies.values())} refused bodies ({len(bodies)} reasons), '
             f'{sum(gaps.values())} gaps ({len(gaps)} reasons), {sum(unreached.values())} unreached.']
    if reached is not None:
        lines.append(f'{reached} bodies reached.')
    for title, counts in [('Refused bodies', bodies), ('All gaps', gaps), ('Unreached', unreached)]:
        lines.extend(['', f'## {title}', ''])
        lines.extend(f'- {n}: {reason}' for reason, n in counts.most_common())
    args.output.write_text('\n'.join(lines) + '\n')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('candidate', type=Path)
    parser.add_argument('--target', help='inventory one source target in place instead of cases')
    parser.add_argument('--runner', type=Path, default=oracle.ROOT / 'zig-out/bin/cases')
    parser.add_argument('--output', type=Path, required=True, help='Markdown path (TSV next to it)')
    parser.add_argument('--cases-dir', type=Path, help='new or empty directory for per-reason case lists')
    parser.add_argument('--filter', default='', help='substring of a case path')
    parser.add_argument('--scratch', type=Path)
    parser.add_argument('--jobs', type=int, choices=(1, 2, 3), default=3)
    args = parser.parse_args()
    if args.output.suffix != '.md':
        parser.error('--output must end in .md')
    if any(name not in os.environ for name in BOOTSTRAP_STD):
        parser.error('set ' + ' and '.join(BOOTSTRAP_STD))
    if args.target:
        if args.filter or args.cases_dir:
            parser.error('--target does not select cases')
        return inventory_target(args)
    paths = case_paths(args.filter)
    if not paths or len(paths) != len({path.name for path in paths}):
        parser.error('select at least one case; case names must be unique')
    os.umask(0o022)
    start = time.monotonic()
    with tempfile.TemporaryDirectory(prefix='kova-inventory-', dir=args.scratch) as work:
        data = sweep(args, paths, Path(work).resolve())
    write_reports(args.output, *data, time.monotonic() - start, cases_dir=args.cases_dir)


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(f'check_inventory: {error}')
