"""Case runner for Linux and macOS."""

import argparse
from dataclasses import dataclass
import hashlib
import json
import os
from pathlib import Path
import re
import resource
import shutil
import sys
from tempfile import TemporaryDirectory

import case_cache
import case_files
import case_program
import case_runtime
import case_snapshot
import case_watch
import chunks
import run_cases
import verdicts
import written_cases


BUILD_ONLY = {b'c-header', b'c-source', b'c-lib', b'c-link', b'c-left-out', b'c-disagree', b'c-name'}
CACHE_COMMANDS = {'check-cache': ('check',), 'fragment-cache': ('build', 'run', 'test'),
                  'std-pack-diff': ('build', 'run', 'test')}
CACHE_PASSES = ('prime', 'cold', 'verify', 'reuse')
PACK_PASSES = ('prime', 'source', 'pack')


def expected(case):
    section = case_files.default_section(case)
    summary, _ = case_snapshot.default_result(section)
    errors = section.partition(b'\nfix of ')[0].split(b'error[')[1:]
    build_only = bool(errors) and all(b']' in e and e.partition(b']')[0] in BUILD_ONLY for e in errors)
    return summary, build_only


# Refused cases where `check` reports fewer errors than the snapshot: (the snapshot's count, `check`'s).
FEWER_IN_CHECK = {'err_borrows': (62, 60), 'err_views': (115, 113)}
ERRORS = re.compile(rb'(\d+) errors?(, \d+ warnings?)?')


def matches(want, build_only, code, out, err, name=None):
    if err:
        return False
    if wanted := ERRORS.fullmatch(want):
        if code == 0:
            return not out and build_only
        # The snapshot holds what `test` reports, and `test` stops earlier in a refused body than `check` does: the case
        # is refused with at least as many errors. Compare exactly again once `test` reports every error `check` reports.
        found = ERRORS.fullmatch(case_snapshot.last_line(out))
        if code != 1 or not found or found[2] != wanted[2]:
            return False
        counts = int(wanted[1]), int(found[1])
        return counts[0] <= counts[1] or counts == FEWER_IN_CHECK.get(name)
    return code == 0


def inputs(case):
    return {p.relative_to(case): os.readlink(p) if p.is_symlink() else hashlib.sha256(p.read_bytes()).digest()
            for p in case.rglob('*') if p.is_symlink() or p.is_file()}


def replayed(line):
    if line.startswith(b'store\t'):
        return True
    if line.startswith(b'world\texact\t'):
        count = line.split(b'\t', 3)[-1]
        return line.count(b'\t') == 3 and count.isdigit() and 0 < int(count) < 2**32
    return False


def fragments(path, require_hit):
    lines = path.read_bytes().split(b'\n')
    path.unlink()  # Each invocation must supply its own results, even on a diagnostic.
    rows = [line for line in lines if line.startswith(b'frag\t')]
    # The fourth field is a body or recipe key unless it names a pack symbol or raw name.
    if require_hit and not any(map(replayed, lines)):
        for row in rows:
            fields = row.split(b'\t', 4)
            if len(fields) >= 4 and b':' not in fields[3]:
                raise ValueError('no keyed fragments replayed from the store')
    return rows


def pack_hits(source, installed):
    """How many fragments the build with packs took from them, by image form. Each must be, byte for byte, the
    definition the build from source compiled under the same form and symbol, one definition for each hit. The source
    build can emit helpers no fixup reaches: only definitions taken from a pack need a match."""
    results, hits = {}, {'hosted': 0, 'written': 0}
    for rows, packed in ((source, False), (installed, True)):
        for row in rows:
            _, form, name, key, *hashes = row.split(b'\t')  # hashes: combined, code, data, fixups, PC
            if len(hashes) != 5:
                raise ValueError(f'invalid fragment row: {row!r}')
            symbol, hit = (form, name), key.startswith(b'pack:')
            if not packed:
                if hit:
                    raise ValueError(f'the build from source took {name!r} from a pack')
                if symbol in results:
                    raise ValueError(f'the build from source defined {name!r} twice')
                results[symbol] = hashes
            elif hit:
                want = results.pop(symbol, None)
                if want != hashes:
                    raise ValueError(f'{form.decode()} {name.decode(errors="replace")} (combined, code, data, fixups, '
                                     f'PC)\nsource: {want}\npack:   {hashes}')
                hits[form.decode()] += 1  # KeyError: a form no pack has
    return hits


def compare_packs(job):
    """Each command's fragments with the installed std packs against those compiled from source; the receipts of
    what matched go to `job.notes`."""
    # STD_PACK_DIFF puts the image's number before each symbol: a package's programs each have a `main`.
    env = job.env | dict(KOVA_CACHE='0', KOVA_CACHE_VERIFY='0', KOVA_INTERNAL_RESULT_HASHES='.fragment-results',
                         KOVA_INTERNAL_RESULT_HASHES_ONLY='1', KOVA_INTERNAL_RESULT_HASHES_ALL='1',
                         KOVA_INTERNAL_STD_PACK_DIFF='1')
    for command in CACHE_COMMANDS['std-pack-diff']:
        for phase in PACK_PASSES:
            settings = env if phase == 'pack' else env | {'KOVA_INTERNAL_NO_STD_PACK': '1'}
            with job.action('build', command):
                result = case_program.command([job.kova, command, job.target], job.copy, settings)
                code, out, err = result
                if code not in (0, 1):
                    return f'{phase} {command}: exit {code}\n{(out + err).decode(errors="replace")}'
                try:
                    rows = fragments(job.copy / '.fragment-results', False)
                    if phase == 'source':
                        source, source_rows = result, rows
                    elif phase == 'pack':
                        hits = pack_hits(source_rows, rows)
                        if result != source:
                            return f'pack {command} differs from source: {result!r} != {source!r}'
                        job.notes.append(f'std pack matched: {job.case.name} {command} '
                                       f'hosted={hits["hosted"]} written={hits["written"]}')
                except (OSError, ValueError, KeyError) as exc:
                    return f'{phase} {command}: {exc}'
    return None


def verify_cache(job, cache):
    if cache == 'std-pack-diff':
        return compare_packs(job)
    # Prime one disposable copy before comparing: development may rewrite the sources.
    cwd = job.copy
    env = job.env.copy()
    builds = cache == 'fragment-cache'
    if builds:
        env.update(KOVA_INTERNAL_RESULT_HASHES='.fragment-results', KOVA_INTERNAL_RESULT_HASHES_ONLY='1')
    for command in CACHE_COMMANDS[cache]:
        for phase in CACHE_PASSES:
            env.update(KOVA_CACHE='0' if phase == 'cold' else '1', KOVA_CACHE_VERIFY='1' if phase == 'verify' else '0')
            variant = command if builds else f"{command} {phase} cache={env['KOVA_CACHE']} verify={env['KOVA_CACHE_VERIFY']}"
            with job.action('build' if builds else 'check', variant):
                result = case_program.command([job.kova, command, job.target], cwd, env)
                code, out, err = result
                if code not in (0, 1):
                    return f'{phase} {command}: exit {code}\n{(out + err).decode(errors="replace")}'
                try:
                    rows = fragments(cwd / '.fragment-results', phase == 'reuse' and code == 0) if builds else []
                except (OSError, ValueError) as exc:
                    return f'{phase} {command}: {exc}'
                if phase == 'prime':
                    continue
                if phase == 'cold':
                    cold, cold_rows = result, rows
                elif result != cold:
                    return f'{phase} {command} differs from cold: {result!r} != {cold!r}'
                elif rows != cold_rows:
                    return f'{phase} {command} fragments differ from cold'


def check_snapshot(job, want, build_only):
    before = inputs(job.cwd)
    with job.action('check'):
        argv = [job.kova, 'check', *([] if job.dev else ['--release']), job.target]
        code, out, err = job.command(argv, job.cwd, job.env)
    if inputs(job.cwd) != before or (job.dev and re.search(rb'^(?:formatted|typed)  ', out, re.M)):
        problem = 'check rewrote its input'
    elif not matches(want, build_only, code, out, err, job.name):
        problem = f'check ended with {case_snapshot.last_line(out)!r}, exit {code}; snapshot: {want!r}'
    else:
        return None
    return f'{problem}\n{(out + err).decode(errors="replace")}'


def check(kova, case, work, shared, cache=None):
    tmp = work / 'tmp'
    tmp.mkdir()
    cc = os.environ.get('CC', '').split() or ['cc']
    row = {'case': case.name, 'class': case_files.case_class(case), 'status': 'not-run'}
    actions = []
    if reason := case_files.missing(case, tmp, cc):
        return row, actions, f'skip {case.name}: {reason}, which its `needs.txt` names; expected.txt kept'
    if (case / 'internals.txt').is_file():
        case_files.target(case)  # Only the compiler action is exempt, not the fixture layout.
        return row, actions, ''
    want, build_only = expected(case)
    case_cache.share_cache(case, tmp, shared)
    job = run_cases.Case(kova, case, work, case_files.environment(case, tmp, cc), actions)
    try:
        problem = verify_cache(job, cache) if cache else check_snapshot(job, want, build_only)
    except ValueError as exc:
        problem = str(exc)
    row['status'] = 'fail' if problem else 'pass'
    return row, actions, f'FAIL {case.name}: {problem}' if problem else '\n'.join(job.notes)


def check_actions(cache):
    if not cache:
        return [('check', None)]
    if cache == 'check-cache':
        return [('check', 'check prime cache=1 verify=0'),
                ('check', 'check cold cache=0 verify=0'),
                ('check', 'check verify cache=1 verify=1'),
                ('check', 'check reuse cache=1 verify=0')]
    passes = PACK_PASSES if cache == 'std-pack-diff' else CACHE_PASSES
    return [('build', command) for command in CACHE_COMMANDS[cache] for _ in passes]


def action_key(action):
    kind = action['kind']
    if 'variant' in action and not isinstance(action['variant'], str):
        raise ValueError(f'{kind}: invalid variant')
    if 'fix_rechecks' in action and (kind not in ('test_default', 'test_variant')
                                     or not case_watch.within_budget(action['fix_rechecks'], fix=True)):
        raise ValueError(f'{kind}: invalid fix timing')
    if not case_watch.within_budget(action['cost']):
        raise ValueError(f'{kind}: invalid action timing')
    return kind, action.get('variant')


def verified_flags(name, mode, action):
    """Check the recorded command against the fixture, not just its action label."""
    kind = action['kind']
    if kind in ('check', 'format', 'doc'):
        return True
    flags = action.get('compiler_flags')
    if not isinstance(flags, list) or not all(isinstance(f, str) for f in flags) or '--internal-verify-lowered' not in flags:
        return False
    if mode == 'release-compile':
        return '--release' in flags
    dev = name.startswith('dev_')
    if kind == 'host':
        required = [action.get('variant', '--sanitize')]
        dev = False
    elif kind == 'run':
        required, _ = case_program.run_args(action['variant'])
    elif kind == 'test_default':
        required = ['--fixes']
    else:
        command, required, _, _ = run_cases.variant(action['variant'])
        dev = dev or command == 'dev'
    if mode in ('checked-heap', 'sanitized-runtime', 'written-static'):
        # Compare selectors exactly: an extra target or runtime changes what was exercised.
        targets = [f for f in required if f.startswith('--target=')]
        if [f for f in flags if f.startswith('--target=')] != targets:
            return False
        runtime = (case_runtime.HEAP, case_runtime.SANITIZE)
        expected = [f for f in required if f.startswith(runtime)]
        if mode == 'checked-heap':
            expected = [case_runtime.HEAP]
        elif mode == 'sanitized-runtime' and all(t == '--target=' + case_files.HOST for t in targets):
            expected = [case_runtime.SANITIZE]
        if [f for f in flags if f.startswith(runtime)] != expected:
            return False
    release = not dev or '--release' in required
    return (('--release' in flags) == release
            and all(f in flags for f in required if f.startswith('--')))


def validate(report, paths, lines, mode='check', target=None, *, retry=frozenset(), native_only=(), cache=None,
             verify_lowered=False):
    """Judge against the selection before staging, not the runner's discovery or its total."""
    try:
        if not paths or not report.read_bytes().endswith(b'\n'):
            return ['empty selection or truncated case report']
        rows = chunks.case_rows(report, paths)
        route = '' if mode == 'ordinary' else target or mode
        skips = verdicts.target_skips(lines)
        # Only the target ratchet can decide whether a decline or failure is a regression.
        failed = sum(row['status'] == 'fail' for row in rows.values()) if target else len(retry)
        failures = verdicts.cases(lines, route, len(paths), failed)
        if not target and not retry:
            failures += chunks.check_rows(rows, route, skips)
        targets = set()
        for name, case in paths.items():
            if any(case_files.target_skip(line, target or case_files.HOST) for line in case_files.needs(case)
                   if line.startswith('targets:')):
                targets.add(name)
            skipped = name in targets or (mode == 'check' and (case / 'internals.txt').is_file())
            if mode == 'release-compile' and name.startswith('dev_'):
                skipped = True
            if not skipped and mode in ('checked-heap', 'sanitized-runtime'):
                skipped = not case_snapshot.executable(case)
            row = rows[name]
            # A failing worker may stop mid-action. The chunk already rejected it;
            # still require complete evidence for every sibling before retrying it alone.
            if name in retry and row['status'] == 'fail':
                continue
            actions = row['timing']['actions']
            if not isinstance(actions, list) or any(not isinstance(a, dict) for a in actions):
                raise ValueError(f'{name}: expected an action list')
            if row['class'] != case_files.case_class(case):
                failures.append(f'{name}: wrong case class')
            if not case_watch.within_budget(row['timing']):
                failures.append(f'{name}: invalid case timing or case over budget')
            if mode == 'written-static':
                written_cases.validate(case, row, skipped or name in native_only, [action_key(a) for a in actions],
                                       target, verify_lowered=verify_lowered)
            else:
                if mode == 'release-compile' and (row.get('first_blocker') or any('fix_rechecks' in a for a in actions)):
                    failures.append(f'{name}: unexpected blocker or fixes in release sweep')
                expected = check_actions(cache) if mode == 'check' else run_cases.expected_actions(case, mode)
                # A native ordinary verdict belongs to the ratchet, but even a known
                # failure must account for the entire action plan.
                statuses = ('pass', 'fail', 'decline') if target and mode == 'ordinary' else ('pass',)
                if (row['status'] not in (('not-run',) if skipped else statuses)
                        or [action_key(a) for a in actions] != ([] if skipped else list(expected))):
                    failures.append(f'{name}: wrong {mode} actions or status')
                    continue
            if verify_lowered and not all(verified_flags(name, mode, a) for a in actions):
                label = 'release' if mode == 'release-compile' else mode
                failures.append(f'{name}: missing verified {label} flags')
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


@dataclass
class Run:
    kova: Path
    shared: Path
    mode: str
    cache: str | None
    target: str | None
    native_only: dict
    update: bool
    verify_lowered: bool = False

    def __call__(self, case, work):
        if self.mode == 'check':
            return check(self.kova, case, work, self.shared, self.cache)
        if self.mode == 'written-static':
            return written_cases.run(self.kova, case, work, self.shared, self.target, self.native_only.get(case.name),
                                     verify_lowered=self.verify_lowered)
        return run_cases.execute(self.kova, case, work, self.shared, self.mode, self.update,
                                 verify_lowered=self.verify_lowered)


@dataclass
class Probe:
    def __call__(self, case, work):
        return True


def main():
    darwin = sys.platform == 'darwin'
    controls = not darwin and sys.argv[1:] == ['--check-containment']
    if controls or sys.argv[1:] == ['--check-coalitions' if darwin else '--check-cgroups']:
        # Exercise admission, accounting and cleanup under the actual delegation.
        [(case, result)] = case_watch.guarded(1, [Path(__file__)], Probe())
        if result is None:
            return 1
        print('cases: coalition containment ready' if darwin else 'cases: cgroup v2 containment ready')
        if controls:
            import check_containment
            check_containment.probe()
            print('cases: watchdog controls passed')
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
    parser.add_argument('--mode', required=True, choices=[
        'check', 'ordinary', 'checked-heap', 'sanitized-runtime', 'written-static', 'release-compile'])
    parser.add_argument('--report', type=Path, required=True)
    parser.add_argument('--filter')
    parser.add_argument('--update', action='store_true')
    parser.add_argument('--verify-lowered', action='store_true')
    parser.add_argument('--target', choices=['linux-arm64', 'macos-arm64'])
    parser.add_argument('--native-only', nargs=2, action='append', default=[], metavar=('CASE', 'REASON'))
    args = parser.parse_args()
    if args.verify_lowered and (args.mode == 'check' or args.target):
        parser.error('--verify-lowered requires a native code-producing mode')
    if args.native_only and not args.target:
        parser.error('--native-only requires --target')
    native_only = dict(args.native_only)
    if args.update and args.mode != 'ordinary':
        parser.error('--update requires ordinary mode')
    if args.target:
        if args.mode != 'written-static':
            parser.error('--target needs written-static')
        if args.target == case_files.HOST:
            if args.native_only or 'KOVA_INTERNAL_RUNNER' in os.environ:
                parser.error('native target does not take a runner or exclusions')
        elif not os.environ.get('KOVA_INTERNAL_RUNNER'):
            parser.error('cross target needs KOVA_INTERNAL_RUNNER')
    if args.jobs < 1:
        parser.error('need at least one job')
    cache = None
    for lane in CACHE_COMMANDS:
        key = 'KOVA_INTERNAL_' + lane.upper().replace('-', '_')
        if key in os.environ:
            # The cache sweeps also audit what a body's key leaves out; packs have no such key.
            contain = None if lane == 'std-pack-diff' else '1'
            if cache or args.mode != 'check' or os.environ.get('KOVA_INTERNAL_CONTAIN') != contain:
                parser.error(f'{key} requires a separate {"contained " if contain else ""}check pass')
            cache = lane
    # Only the runner selects a sweep. Warm-up and case children get the actual cache controls.
    os.environ.pop('KOVA_INTERNAL_CHECK_CACHE', None)
    os.environ.pop('KOVA_INTERNAL_STD_PACK_DIFF', None)
    for key in ('KOVA_CASE_TRACE', 'KOVA_INTERNAL_STD_PREFIX_DIFF'):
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
    # Darwin rejects even resetting the current stack limit. The launchd
    # worker verifies that it matches this process instead.
    if not darwin and (hard == resource.RLIM_INFINITY or hard >= 8 << 20):
        resource.setrlimit(resource.RLIMIT_STACK, (8 << 20, hard))
    failed = skipped = declined = 0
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
        # Native targets also build the ordinary sanitizer and C host variants.
        warm_mode = 'ordinary' if args.target == case_files.HOST else args.mode
        shared = case_cache.warm(kova, cases, Path(scratch), warm_mode)

        run = Run(kova, shared, args.mode, cache, args.target, native_only, args.update, args.verify_lowered)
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
            declined += args.mode == 'release-compile' and row['status'] == 'decline'
            failed += row['status'] == 'fail'
            print(json.dumps(row, separators=(',', ':')), file=report)
    if skipped:
        print(f'cases: {skipped} case(s) skipped for missing prerequisites, named above')
    scope = f'{len(names)} cases'
    if args.filter and not args.update:
        scope = f'{len(names)} of {len(paths)} cases (filter: {args.filter})'
    prefix = '' if args.mode == 'ordinary' else (args.target or args.mode) + ' '
    print(f'{prefix}cases: {scope}, {failed + declined} failed')
    if written:
        print(*written_cases.summary(details, args.target), sep='\n')
    return 125 if declined else int(bool(failed))


if __name__ == '__main__':
    sys.exit(main())
