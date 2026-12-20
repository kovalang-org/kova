"""Focused check pass: compare the front end with the default test's diagnostic count."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import resource
import shutil
import subprocess
import sys
import time

import case_files
import case_watch
import chunks
import verdicts


BUILD_ONLY = {b'c-header', b'c-source', b'c-lib', b'c-link', b'c-left-out', b'c-disagree', b'c-name'}


def last_line(text):
    return text.rstrip(b'\n').rpartition(b'\n')[2]


def expected(case):
    text = (case / 'expected.txt').read_bytes()
    override = case / 'expected-epoll.txt'
    if override.is_file():
        reason, newline, text = override.read_bytes().partition(b'\n')
        if not newline or not reason.startswith(b'# ') or not reason[2:].strip():
            raise ValueError(f'{override.name} needs a # reason')
    section = re.split(rb'\n(?:test: |run: |library: |format: |doc:\n)', text, maxsplit=1)[0].rstrip(b'\n')
    shown, _, status = section.rpartition(b'\n')
    if not status.startswith(b'exit: '):
        raise ValueError('snapshot first section must end with `exit: `')
    summary = last_line(shown.partition(b'\n\nfix of ')[0])
    errors = section.partition(b'\nfix of ')[0].split(b'error[')[1:]
    build_only = bool(errors) and all(b']' in e and e.partition(b']')[0] in BUILD_ONLY for e in errors)
    return summary, build_only


def matches(want, build_only, code, out, err):
    if err:
        return False
    if re.match(rb'\d+ errors?(?:,|$)', want):
        return (code == 1 and last_line(out) == want) or (code == 0 and not out and build_only)
    return code == 0


def inputs(case):
    return {p.relative_to(case): os.readlink(p) if p.is_symlink() else hashlib.sha256(p.read_bytes()).digest()
            for p in case.rglob('*') if p.is_symlink() or p.is_file()}


def check(kova, case, work):
    tmp = work / 'tmp'
    tmp.mkdir()
    cc = os.environ.get('CC', '').split() or ['cc']
    row = {'case': case.name, 'class': case_files.case_class(case), 'status': 'not-run'}
    actions = []
    if reason := case_files.missing(case, tmp, cc):
        return row, actions, f'skip {case.name}: {reason}, which its `needs.txt` names; expected.txt kept'
    target = case_files.target(case)
    if (case / 'internals.txt').is_file():
        return row, actions, ''
    want, build_only = expected(case)
    env = case_files.environment(case, tmp, cc)
    dev = case.name.startswith('dev_')
    if dev:
        case = shutil.copytree(case, tmp / 'dev-copy' / case.name, symlinks=True)
    before = inputs(case)
    argv = [kova, 'check', *([] if dev else ['--release']), target]
    (work / 'active').write_text('check')
    start, cpu = time.monotonic_ns(), resource.getrusage(resource.RUSAGE_CHILDREN)
    # Files, not pipes: a grandchild holding the streams open must not hide a worker exit.
    with (work / 'out').open('w+b') as stdout, (work / 'err').open('w+b') as stderr:
        code = subprocess.run(argv, cwd=case, env=env, stdout=stdout, stderr=stderr).returncode
        end = resource.getrusage(resource.RUSAGE_CHILDREN)
        cost = dict(wall_us=(time.monotonic_ns() - start) // 1000,
                    cpu_us=round(1e6 * (end.ru_utime + end.ru_stime - cpu.ru_utime - cpu.ru_stime)))
        actions.append(dict(kind='check', cost=cost))
        stdout.seek(0)
        stderr.seek(0)
        out, err = stdout.read(), stderr.read()
    if inputs(case) != before or (dev and re.search(rb'^(?:formatted|typed)  ', out, re.M)):
        problem = 'check rewrote its input'
    elif not matches(want, build_only, code, out, err):
        problem = f'check ended with {last_line(out)!r}, exit {code}; snapshot: {want!r}'
    else:
        row['status'] = 'pass'
        return row, actions, ''
    row['status'] = 'fail'
    return row, actions, f'FAIL {case.name}: {problem}\n{(out + err).decode(errors="replace")}'


def within_budget(cost):
    return all(type(cost[key]) is int and 0 <= cost[key] < limit
               for key, limit in (('cpu_us', case_watch.CPU_US), ('wall_us', case_watch.WALL_US)))


def validate(report, paths, lines):
    """Judge against the selection before staging, not the runner's discovery or its total."""
    try:
        if not paths or not report.read_bytes().endswith(b'\n'):
            return ['empty selection or truncated check report']
        rows = chunks.case_rows(report, paths)
        failures = verdicts.cases(lines, 'check', len(paths)) + chunks.check_rows(rows, 'check')
        skips = verdicts.target_skips(lines)
        targets = set()
        for name, case in paths.items():
            if any(case_files.target_skip(line) for line in case_files.needs(case) if line.startswith('targets:')):
                targets.add(name)
            skipped = name in targets or (case / 'internals.txt').is_file()
            row = rows[name]
            actions = row['timing']['actions']
            if row['class'] != case_files.case_class(case):
                failures.append(f'{name}: wrong check class')
            if not within_budget(row['timing']) or any(not within_budget(a['cost']) for a in actions):
                failures.append(f'{name}: invalid check timing or case over budget')
            if (row['status'] != ('not-run' if skipped else 'pass') or not isinstance(actions, list)
                    or [action['kind'] for action in actions] != ([] if skipped else ['check'])
                    or any('variant' in action or 'fix_rechecks' in action for action in actions)):
                failures.append(f'{name}: wrong check actions or status')
        if skips != targets:
            failures.append('check skips disagree with needs.txt')
        return failures
    except (OSError, ValueError, KeyError, TypeError) as exc:
        return [f'invalid check report: {exc}']


def main():
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument('kova', type=Path)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--jobs', type=int, default=1)
    parser.add_argument('--mode', required=True, choices=['check'])
    parser.add_argument('--report', type=Path, required=True)
    parser.add_argument('--filter')
    args = parser.parse_args()
    if args.jobs < 1:
        parser.error('need at least one job')
    for key in ('KOVA_CASE_TRACE', 'KOVA_INTERNAL_STD_PREFIX_DIFF', 'KOVA_INTERNAL_CHECK_CACHE',
                'KOVA_INTERNAL_FRAGMENT_CACHE', 'KOVA_INTERNAL_STD_PACK_DIFF'):
        if key in os.environ:
            parser.error(f'{key} requests a different pass, not focused check')
    kova = args.kova.resolve(strict=True)
    paths = {}
    for case in case_files.directories(args.directory.resolve(strict=True)):
        for path in ([case] if (case / 'expected.txt').is_file() else case_files.directories(case)):
            if path.name in paths:
                parser.error(f'duplicate case {path.name}')
            paths[path.name] = path
    names = chunks.select(paths, args.filter.split(',')) if args.filter is not None else paths
    if not names:
        parser.error('no matching cases')
    cases = [paths[name] for name in sorted(names)]
    resource.setrlimit(resource.RLIMIT_STACK, (8 << 20, resource.getrlimit(resource.RLIMIT_STACK)[1]))
    failed = skipped = 0
    with args.report.open('x', buffering=1) as report:
        for case, result in case_watch.guarded(args.jobs, cases, lambda c, work: check(kova, c, work)):
            if result is None:
                row = {'case': case.name, 'status': 'fail', 'class': 'eligible'}
                message = f'FAIL {case.name}: case worker failed'
            else:
                (row, actions, message), timing = result
                row['timing'] = dict(timing, actions=actions)
            if message:
                print(message, flush=True)
            skipped += message.startswith('skip ')
            failed += row['status'] == 'fail'
            print(json.dumps(row, separators=(',', ':')), file=report)
    if skipped:
        print(f'cases: {skipped} case(s) skipped for missing prerequisites, named above')
    scope = f'{len(names)} of {len(paths)} cases (filter: {args.filter})' if args.filter else f'{len(names)} cases'
    print(f'check cases: {scope}, {failed} failed')
    return int(bool(failed))


if __name__ == '__main__':
    sys.exit(main())
