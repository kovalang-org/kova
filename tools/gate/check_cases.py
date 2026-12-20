"""Case runner on Linux x86-64."""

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
from tempfile import TemporaryDirectory
import time

import case_cache
import case_files
import case_snapshot
import case_watch
import chunks
import run_cases
import verdicts
import written_cases


BUILD_ONLY = {b'c-header', b'c-source', b'c-lib', b'c-link', b'c-left-out', b'c-disagree', b'c-name'}


def last_line(text):
    return text.rstrip(b'\n').rpartition(b'\n')[2]


def expected(case):
    section = case_files.default_section(case)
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


def action_key(action):
    kind = action['kind']
    if 'variant' in action and not isinstance(action['variant'], str):
        raise ValueError(f'{kind}: invalid variant')
    if 'fix_rechecks' in action and (kind not in ('test_default', 'test_variant')
                                     or not within_budget(action['fix_rechecks'])):
        raise ValueError(f'{kind}: invalid fix timing')
    if not within_budget(action['cost']):
        raise ValueError(f'{kind}: invalid action timing')
    return kind, action.get('variant')


def validate(report, paths, lines, mode='check', target=None, *, retry=frozenset(), native_only=()):
    """Judge against the selection before staging, not the runner's discovery or its total."""
    try:
        if not paths or not report.read_bytes().endswith(b'\n'):
            return ['empty selection or truncated case report']
        rows = chunks.case_rows(report, paths)
        route = '' if mode == 'ordinary' else mode
        skips = verdicts.target_skips(lines)
        # Only the target ratchet can decide whether a decline or failure is a regression.
        failed = sum(row['status'] == 'fail' for row in rows.values()) if target else len(retry)
        failures = verdicts.cases(lines, target or route, len(paths), failed)
        if not target and not retry:
            failures += chunks.check_rows(rows, route, skips)
        targets = set()
        for name, case in paths.items():
            if any(case_files.target_skip(line, target or case_files.HOST) for line in case_files.needs(case)
                   if line.startswith('targets:')):
                targets.add(name)
            skipped = name in targets or (mode == 'check' and (case / 'internals.txt').is_file())
            if not skipped and mode in ('checked-heap', 'sanitized-runtime'):
                skipped = not case_snapshot.executable(case)
            row = rows[name]
            # A failing worker may stop mid-action. The chunk already rejected it;
            # still require complete evidence for every sibling before retrying it alone.
            if name in retry and row['status'] == 'fail':
                continue
            actions = row['timing']['actions']
            if not isinstance(actions, list):
                raise ValueError(f'{name}: expected an action list')
            if row['class'] != case_files.case_class(case):
                failures.append(f'{name}: wrong case class')
            if not within_budget(row['timing']):
                failures.append(f'{name}: invalid case timing or case over budget')
            if mode == 'written-static':
                written_cases.validate(case, row, skipped or name in native_only, [action_key(a) for a in actions], target)
                continue
            expected = [('check', None)] if mode == 'check' else run_cases.expected_actions(case, mode)
            if (row['status'] != ('not-run' if skipped else 'pass')
                    or [action_key(a) for a in actions] != ([] if skipped else list(expected))):
                failures.append(f'{name}: wrong {mode} actions or status')
        if mode == 'written-static':
            for total in written_cases.summary([row['written_static'] for row in rows.values()], target):
                if total not in lines:
                    failures.append('expected ' + total)
        if skips != targets:
            failures.append('case skips disagree with needs.txt')
        return failures
    except (OSError, ValueError, KeyError, TypeError) as exc:
        return [f'invalid case report: {exc}']


def publish(staged, case, actions):
    # The worker writes only its private copy. Even a completed worker can fail
    # the watchdog (budget or leftover child), or omit an action.
    # Only the proposed exit comes from staging, never the worker's copy of the fixtures.
    expected = run_cases.expected_actions(case, 'ordinary', snapshot_dir=staged)
    if [action_key(a) for a in actions] != list(expected):
        raise ValueError('wrong ordinary actions')
    files = [case_files.snapshot_file(staged)[0]]
    if (case / 'docs.txt').is_file() and (case / 'expected-docs.txt').is_file():
        files.append(staged / 'expected-docs.txt')
    with TemporaryDirectory(dir=case) as tmp:
        pending = []
        for source in files:
            dest = case / source.name
            if dest.exists() and source.read_bytes() == dest.read_bytes():
                continue
            ready = Path(tmp) / source.name
            shutil.copy(source, ready)
            pending.append((ready, dest))
        if not pending:
            return
        ready, dest = pending[0]
        if len(pending) == 2:
            # Separate docs always exist, even when creating the first snapshot.
            # Keep their old inode until both replacements have succeeded.
            docs, original = pending[1]
            backup = Path(tmp) / 'original-docs'
            backup.hardlink_to(original)
            docs.replace(original)
        try:
            ready.replace(dest)
        except OSError:
            if len(pending) == 2:
                backup.replace(original)
            raise


def main():
    if sys.argv[1:] == ['--check-cgroups']:
        # Exercise admission, accounting and cleanup under the actual delegation.
        [(case, result)] = case_watch.guarded(1, [Path(__file__)], lambda case, work: None)
        if result is None:
            return 1
        print('cases: cgroup v2 containment ready')
        return 0
    if len(sys.argv) == 4 and sys.argv[1] == '-' and sys.argv[3] == '--list':
        for subject in case_files.directories(Path(sys.argv[2])):
            for case in case_files.directories(subject):
                print(json.dumps({'case': case.name, 'class': case_files.case_class(case)}))
        return 0
    parser = argparse.ArgumentParser(allow_abbrev=False)
    parser.add_argument('kova', type=Path)
    parser.add_argument('directory', type=Path)
    parser.add_argument('--jobs', type=int, default=1)
    parser.add_argument('--mode', required=True, choices=['check', 'ordinary', 'checked-heap', 'sanitized-runtime', 'written-static'])
    parser.add_argument('--report', type=Path, required=True)
    parser.add_argument('--filter')
    parser.add_argument('--update', action='store_true')
    parser.add_argument('--target', choices=['linux-arm64'])
    parser.add_argument('--native-only', nargs=2, action='append', default=[], metavar=('CASE', 'REASON'))
    args = parser.parse_args()
    if args.native_only and not args.target:
        parser.error('--native-only requires --target')
    native_only = dict(args.native_only)
    if args.update and args.mode != 'ordinary':
        parser.error('--update requires ordinary mode')
    if args.target and (args.mode != 'written-static' or not os.environ.get('KOVA_INTERNAL_RUNNER')):
        parser.error('--target needs written-static and KOVA_INTERNAL_RUNNER')
    if args.jobs < 1:
        parser.error('need at least one job')
    for key in ('KOVA_CASE_TRACE', 'KOVA_INTERNAL_STD_PREFIX_DIFF', 'KOVA_INTERNAL_CHECK_CACHE',
                'KOVA_INTERNAL_FRAGMENT_CACHE', 'KOVA_INTERNAL_STD_PACK_DIFF'):
        if key in os.environ:
            parser.error(f'{key} requests a different pass, not a focused pass')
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
    names = sorted(names)
    hard = resource.getrlimit(resource.RLIMIT_STACK)[1]
    if hard == resource.RLIM_INFINITY or hard >= 8 << 20:
        resource.setrlimit(resource.RLIMIT_STACK, (8 << 20, hard))
    failed = skipped = 0
    with args.report.open('x', buffering=1) as report, TemporaryDirectory(prefix='kova-warm-') as scratch:
        if args.update:
            staged = Path(scratch) / 'cases'
            chunks.stage_cases(paths, staged, names)
            cases = [staged / name for name in names]
            # A grouped case can be selected before its first snapshot exists.
            for case in cases:
                base = case / 'expected.txt'
                if not base.exists() and not base.is_symlink():
                    base.touch()
        else:
            cases = [paths[name] for name in names]
        written = args.mode == 'written-static'
        details = []
        if args.mode != 'check':
            resource.setrlimit(resource.RLIMIT_CORE, (1, 1))
            shared = case_cache.warm(kova, cases, Path(scratch), args.mode)

        def run(case, work):
            if args.mode == 'check':
                return check(kova, case, work)
            if written:
                return written_cases.run(kova, case, work, shared, args.target, native_only.get(case.name))
            return run_cases.execute(kova, case, work, shared, args.mode, args.update)

        for case, result in case_watch.guarded(args.jobs, cases, run):
            if result is None:
                row = {'case': case.name, 'status': 'fail', 'class': 'eligible'}
                message = f'FAIL {case.name}: case worker failed'
            else:
                (row, actions, message), timing = result
                row['timing'] = dict(timing, actions=actions)
                if args.update and row['status'] == 'pass':
                    try:
                        publish(case, paths[case.name], actions)
                    except (OSError, ValueError) as exc:
                        row['status'] = 'fail'
                        message = f'FAIL {case.name}: {exc}'
            if written:
                details.append(row.setdefault('written_static', written_cases.detail('failed')))
            if message:
                print(message, flush=True)
            skipped += message.startswith('skip ')
            failed += row['status'] == 'fail'
            print(json.dumps(row, separators=(',', ':')), file=report)
    if skipped:
        print(f'cases: {skipped} case(s) skipped for missing prerequisites, named above')
    scope = f'{len(names)} cases'
    if args.filter and not args.update:
        scope = f'{len(names)} of {len(paths)} cases (filter: {args.filter})'
    prefix = '' if args.mode == 'ordinary' else (args.target or args.mode) + ' '
    print(f'{prefix}cases: {scope}, {failed} failed')
    if written:
        print(*written_cases.summary(details, args.target), sep='\n')
    return int(bool(failed))


if __name__ == '__main__':
    sys.exit(main())
