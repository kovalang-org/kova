"""Case runner for Linux and macOS."""

import argparse
from dataclasses import dataclass
import hashlib
from itertools import zip_longest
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
import windows_target
from incremental import worker_census


BUILD_ONLY = {b'c-header', b'c-source', b'c-lib', b'c-link', b'c-left-out', b'c-disagree', b'c-name'}
PACK_COMMANDS = {'build': ('build',), 'run': ('run',), 'test': ('test',), 'release': ('test', '--release')}
PACK_PASSES = ('prime', 'source', 'pack')


def sole_target(case):
    # Match package::stated_targets: only the first targets line before any table
    # can select a foreign build. General TOML also accepts lists Kova rejects.
    manifest = case / 'kova.toml'
    if not manifest.is_file():
        return None
    for raw in manifest.read_bytes().split(b'\n'):
        line = raw.strip(b' \t\r')
        if line.startswith(b'['):
            break
        key, eq, value = line.partition(b'=')
        if eq and key.rstrip(b' \t') == b'targets':
            match = re.fullmatch(rb'[ \t]*\[[ \t]*"([a-z0-9_-]+)"[ \t]*\][ \t]*(?:#.*)?', value)
            return match[1].decode() if match else None


def missing_pack_runtime(case, kova):
    target = windows_target.TARGETS.get(sole_target(case))
    if target and not (kova.resolve().with_name('kova-runtime') / target.runtime).exists():
        return target.name


def check_takes_target(case, summary):
    # Unlike test, check takes the package's sole native target even on another machine.
    return summary == b'1 error' and sole_target(case) in case_files.TARGETS - {case_files.HOST, 'browser-wasm'}


def expected(case):
    section = case_files.default_section(case)
    summary, status = case_snapshot.default_result(section)
    diagnostics = section.partition(b'\nfix of ')[0]
    if status == b'1' and target_errors(diagnostics, summary):
        return summary, check_takes_target(case, summary)
    errors = diagnostics.split(b'error[')[1:]
    build_only = bool(errors) and all(b']' in e and e.partition(b']')[0] in BUILD_ONLY for e in errors)
    return summary, build_only


# Refused cases where `check` reports fewer errors than the snapshot: (the snapshot's count, `check`'s).
FEWER_IN_CHECK = {'err_borrows': (63, 61), 'err_views': (118, 116)}
ERRORS = re.compile(rb'(\d+) errors?(, \d+ warnings?)?')


def target_errors(text, summary):
    count = ERRORS.fullmatch(summary)
    if not count:
        return False
    codes = [text.startswith(b'package-target]:', match.end()) for match in case_snapshot.ERROR.finditer(text)]
    return len(codes) == int(count[1]) > 0 and all(codes)


def target_refusal(case):
    # A test can refuse a sole foreign target that check will take. Only a
    # refusal shared by both commands stops check before it reaches a body.
    section = case_files.default_section(case)
    summary, status = case_snapshot.default_result(section)
    return (status == b'1' and target_errors(section.partition(b'\nfix of ')[0], summary)
            and not check_takes_target(case, summary))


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


def fragments(path):
    lines = path.read_bytes().split(b'\n')
    path.unlink()  # Each invocation must supply its own results, even on a diagnostic.
    return [line for line in lines if line.startswith((b'frag\t', b'facts\t'))]


def same_facts(source, installed):
    """How many functions a release build took from its pack. The code differs from the source build's, but what callers
    are compiled from may not: the convention and all the optimiser knows of the body. A fact the pack doesn't carry,
    or loses, is a pass that no longer sees through calls into std, which no output shows."""
    facts, packed = ({}, {}), set()
    for told, rows in zip(facts, (source, installed)):
        for row in rows:
            kind, form, name, *rest = row.split(b'\t')
            if kind == b'facts':
                told[name] = rest
            elif rest[0].startswith(b'pack:'):
                if rows is source:
                    raise ValueError(f'the build from source took {name!r} from a pack')
                packed.add(name)
    linked = packed & facts[1].keys()  # What the program calls; the rest only packed code does.
    # An `image` row, one an image, is what the image needs at its start, as the hash seed: a packed function's record
    # stands for its body there too.
    images = {name for told in facts for name in told if re.fullmatch(rb'(\d+:)?image', name)}
    for name in sorted(linked | images):
        if facts[0].get(name) != facts[1].get(name):
            raise ValueError(f'what callers of {name!r} are told\nsource: {facts[0].get(name)}\npack:   {facts[1].get(name)}')
    # A `record` row is what the pack holds of a function linked from it, called by the program or by packed code alone.
    records = [name for name in facts[1] if re.match(rb'(\d+:)?record\|', name)]
    for name in records:
        told = facts[0].get(name.replace(b'record|', b'kova|', 1))
        if not told or told[-1:] != facts[1][name]:
            raise ValueError(f'the pack\'s {name!r}\nsource: {told}\npack:   {facts[1][name]}')
    return len(records)


def pack_hits(source, installed):
    """How many fragments the build with packs took from them, by image form. Both builds must hold the same
    definitions in the same order, byte for byte: an image doesn't show where its code came from."""
    images, hits = ([], []), {'hosted': 0, 'written': 0}
    for image, rows in zip(images, (source, installed)):
        for row in rows:
            _, form, name, key, *hashes = row.split(b'\t')  # hashes: combined, code, data, fixups, PC
            if len(hashes) != 5:
                raise ValueError(f'invalid fragment row: {row!r}')
            image.append((form, name, *hashes))
            if key.startswith(b'pack:'):
                if rows is source:
                    raise ValueError(f'the build from source took {name!r} from a pack')
                hits[form.decode()] += 1  # KeyError: a form no pack has
        if len({row[:2] for row in image}) != len(image):
            raise ValueError('a build defined a name twice')
    for at, (want, got) in enumerate(zip_longest(*images)):
        if want != got:
            raise ValueError(f'fragment {at} (form, name, combined, code, data, fixups, PC)\n'
                             f'source: {want}\npack:   {got}')
    return hits


def compare_packs(job):
    """Each development command's fragments with the installed std packs against those compiled from source, and what a
    release build knows of the functions it links; the receipts of what matched go to `job.notes`."""
    # STD_PACK_DIFF compiles a development program's own code as the packs' is, and puts the image's number before each
    # symbol: a package's programs each have a `main`.
    env = job.env | dict(KOVA_CACHE='0', KOVA_INTERNAL_RESULT_HASHES='.fragment-results',
                         KOVA_INTERNAL_RESULT_HASHES_ONLY='1', KOVA_INTERNAL_STD_PACK_DIFF='1')
    for command, words in PACK_COMMANDS.items():
        for phase in PACK_PASSES:
            settings = env if phase == 'pack' else env | {'KOVA_INTERNAL_NO_STD_PACK': '1'}
            with job.action('build', command):
                result = case_program.command([job.kova, *words, job.target], job.copy, settings)
                code, out, err = result
                if code not in (0, 1):
                    return f'{phase} {command}: exit {code}\n{(out + err).decode(errors="replace")}'
                try:
                    rows = fragments(job.copy / '.fragment-results')
                    if phase == 'source':
                        source, source_rows = result, rows
                    elif phase == 'pack':
                        if result != source:
                            return f'pack {command} differs from source: {result!r} != {source!r}'
                        if command == 'release':
                            job.notes.append(f'std pack matched: {job.case.name} release '
                                             f'functions={same_facts(source_rows, rows)}')
                            continue
                        hits = pack_hits(source_rows, rows)
                        job.notes.append(f'std pack matched: {job.case.name} {command} '
                                       f'hosted={hits["hosted"]} written={hits["written"]}')
                except (OSError, ValueError, KeyError) as exc:
                    return f'{phase} {command}: {exc}'
    return None


# Diagnostic heads only: source excerpts and fix advice have their own snapshots.
DIAGNOSTIC = re.compile(r'^([^\n]+?):(\d+):(\d+): (error|warning)\[([^]]+)\]: (.*)$', re.M)


def worker_check(job, text):
    # Release promotes warnings and can reject valid development code. Ask the development
    # command on a writable copy for those rows. Its places refer to the text it leaves.
    cwd = job.cwd
    if not job.dev and text:
        cwd = job.copy
        status, text, err = case_program.command([job.kova, 'check', job.target], cwd, job.env | {'KOVA_INTERNAL_TIDY': '0'})
        if status not in (0, 1) or err:
            return f'development check exited {status}: {err!r}'
    before = inputs(cwd)
    opened = []
    for name in before:
        if len(name.parts) > 1 and (name.parts[0] not in ('src', 'cmd') or 'testdata' in name.parts):
            continue
        path = cwd / name
        if not path.is_symlink() and (name.suffix == '.kova' or str(name) in ('c.h', 'kova.toml')):
            opened.append(dict(path=str(path), text=path.read_bytes().decode()))
    request = dict(job='check', target=str(cwd / job.target), open=opened, names=True)
    with (job.work / 'request.json').open('w+b') as data:
        data.write(json.dumps(request).encode())
        data.seek(0)
        status, out, err = case_program.command([job.kova, '--internal-lsp-worker'], cwd, job.env, stdin=data)
    if status or err or inputs(cwd) != before:
        return f'editor check exited {status}, wrote a source or wrote to stderr: {err!r}'
    answer = json.loads(out)
    heads = DIAGNOSTIC.findall(text.decode())
    # The command can diagnose a broken fetch or an invalid remote manifest. Neither
    # leaves the required dependency in the cache, so no offline check can take place.
    if heads and all(name.endswith('kova.toml') for name, *_ in heads) and any(
            code in ('deps-fetch', 'deps-hash', 'deps-path') for *_, code, message in heads
    ) and not answer['checked'] and answer.get('missing_dependency') and not answer['errors']:
        return None
    wanted = []
    for name, line, col, kind, code, message in heads:
        path = cwd / name
        # The CLI uses a package label rather than the cache path for a Git dependency.
        label, _, rest = name.partition('/')
        if '@' in label and not path.exists():
            cache = Path(job.env['XDG_CACHE_HOME']) / 'kova/deps'
            for manifest in cache.glob('b3-*/kova.toml'):
                fields = dict(re.findall(r'^(name|version) *= *"([^"]+)"', manifest.read_text(), re.M))
                if label == f"{fields.get('name')}@{fields.get('version')}":
                    path = manifest.parent / rest
                    break
        column = int(col) - 1
        if (column or code == 'c-header') and path.is_file():
            row = path.read_bytes().split(b'\n')[int(line) - 1]
            if code == 'c-header':
                # The C reader drops the initial BOM and counts Unicode scalars.
                prefix = row.decode()[:column + int(line == '1' and row.startswith(b'\xef\xbb\xbf'))]
            else:
                prefix = row[:column].decode()
            column = len(prefix.encode('utf-16-le')) // 2
        wanted.append((os.path.normpath(path), int(line) - 1, column, kind == 'warning', code, message))
    if not wanted and not answer['checked']:
        return f'editor check stopped: {answer}'
    for item in answer['errors']:
        key = (item['path'], *item['range'][:2], item['warning'], item['name'])
        for i, row in enumerate(wanted):
            # A failed trial appends its own diagnostic after the primary one. An editor
            # request for diagnostics alone does not try doubtful fixes.
            if row[:-1] == key and (row[-1] == item['message'] or
                                    (item['doubtful'] and row[-1].startswith(item['message'] + '; '))):
                wanted.pop(i)
                break
        else:
            return f"editor check only: {key} {item['message']!r}, text: {wanted[:2]}"
    if wanted:
        return f'text check only: {wanted[:2]}, editor: {answer.get("reason")}'

    if answer['checked']:
        try:
            stopped = b'so this error is a warning until `--release`' in text
            stats = worker_census.worker(opened, answer, stopped)
        except (KeyError, ValueError, IndexError, TypeError) as exc:
            return f'editor names: {exc}'
        job.notes.append(f'editor names: {job.name} {stats}')


def compare_worker(name, seed):
    # Rotate one case in sixteen daily, independently of order and sharding.
    return seed is None or hashlib.sha256(f'{seed}:{name}'.encode()).digest()[0] < 16


def check_snapshot(job, want, build_only, worker_seed):
    before = inputs(job.cwd)
    with job.action('check'):
        argv = [job.kova, 'check', *([] if job.dev else ['--release']), job.target]
        # A read of the checker's tables that nobody notes (src/cells) stops the compiler, and so does one of a type that
        # no recorded answer tells of (src/checker/untold_types.kova). The bodies are checked last to first, and each
        # must say what it says when they are checked first to last. They are also left unread until then, as those of a
        # file that an earlier check saw, and what is said must not depend on that either.
        proofs = {'KOVA_INTERNAL_RECORD_READS': '1', 'KOVA_INTERNAL_RECORD_TYPES': '1', 'KOVA_INTERNAL_CHECK_BACKWARDS': '1',
                  'KOVA_INTERNAL_UNREAD_BODIES': '1'}
        if 'KOVA_INTERNAL_FACTS_CENSUS' in job.env:
            # The ownership verifier of a census asks more of the types than a check does, in the name of the same body.
            del proofs['KOVA_INTERNAL_RECORD_TYPES']
        # Compare with the worker on the text as written, including missing marks.
        env = job.diagnostic_env
        code, out, err = job.command(argv, job.cwd, env | proofs)
        forwards = job.command(argv, job.cwd, env) if b'[' in out else (code, out, err)
        if inputs(job.cwd) != before or (job.dev and re.search(rb'^(?:formatted|typed)  ', out, re.M)):
            problem = 'check rewrote its input'
        elif not matches(want, build_only, code, out, err, job.name):
            problem = f'check ended with {case_snapshot.last_line(out)!r}, exit {code}; snapshot: {want!r}'
        elif ('KOVA_INTERNAL_FACTS_CENSUS' in job.env and code == 1 and target_refusal(job.case)
              and not target_errors(out, case_snapshot.last_line(out))):
            problem = 'expected a package target refusal before checking'
        elif (forwards[0], sorted(forwards[1].splitlines())) != (code, sorted(out.splitlines())):
            # Messages at one place may stand in either order.
            problem = f'check says something else first to last:\n{forwards[1].decode(errors="replace")}\nand last to first:'
        else:
            if 'KOVA_INTERNAL_FACTS_CENSUS' not in job.env and compare_worker(job.name, worker_seed):
                return worker_check(job, forwards[1])
            return None
        return f'{problem}\n{(out + err).decode(errors="replace")}'


def check(kova, case, work, shared, packs=False, worker_seed=None):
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
    if packs and (missing := missing_pack_runtime(case, kova)):
        row['missing_runtime'] = missing
        return row, actions, ''
    case_cache.share_cache(case, tmp, shared)
    job = run_cases.Case(kova, case, work, case_files.environment(case, tmp, cc), actions)
    try:
        problem = compare_packs(job) if packs else check_snapshot(job, want, build_only, worker_seed)
    except ValueError as exc:
        problem = str(exc)
    row['status'] = 'fail' if problem else 'pass'
    return row, actions, f'FAIL {case.name}: {problem}' if problem else '\n'.join(job.notes)


def check_actions(packs):
    if not packs:
        return [('check', None)]
    return [('build', command) for command in PACK_COMMANDS for _ in PACK_PASSES]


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


def validate(report, paths, lines, mode='check', target=None, *, retry=frozenset(), pack_compiler=None,
             verify_lowered=False):
    """Judge against the selection before staging, not the runner's discovery or its total."""
    try:
        if not paths:
            return ['empty selection']
        rows = chunks.case_rows(report, paths)
        route = '' if mode == 'ordinary' else target or mode
        skips = verdicts.target_skips(lines)
        # Only the target lane can decide whether a decline or failure is a regression.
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
            if pack_compiler and not skipped:
                missing = missing_pack_runtime(case, pack_compiler)
                if row.get('missing_runtime') != missing:
                    failures.append(f'{name}: wrong missing runtime')
                skipped = bool(missing)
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
                written_cases.validate(case, row, skipped, [action_key(a) for a in actions],
                                       target, verify_lowered=verify_lowered)
            else:
                if mode == 'release-compile' and (row.get('first_blocker') or any('fix_rechecks' in a for a in actions)):
                    failures.append(f'{name}: unexpected blocker or fixes in release sweep')
                expected = check_actions(pack_compiler) if mode == 'check' else run_cases.expected_actions(case, mode)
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
    packs: bool
    target: str | None
    update: bool
    verify_lowered: bool = False
    unjudged: bool = False
    development: bool = False
    heap: bool = False
    worker_seed: int | None = None

    def __call__(self, case, work):
        if self.mode == 'check':
            return check(self.kova, case, work, self.shared, self.packs, self.worker_seed)
        if self.mode == 'written-static':
            return written_cases.run(self.kova, case, work, self.shared, self.target,
                                     verify_lowered=self.verify_lowered, unjudged=self.unjudged,
                                     development=self.development, heap=self.heap)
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
    parser.add_argument('--worker-seed', type=int)
    parser.add_argument('--update', action='store_true')
    parser.add_argument('--verify-lowered', action='store_true')
    parser.add_argument('--target', choices=['linux-arm64', 'macos-arm64', 'browser-wasm', 'windows-x86_64', 'windows-arm64', 'android-arm64', 'android-x86_64', 'ios-arm64'])
    parser.add_argument('--unjudged', action='store_true')
    parser.add_argument('--development', action='store_true')
    parser.add_argument('--heap', action='store_true')
    args = parser.parse_args()
    if args.verify_lowered and (args.mode == 'check' or args.target):
        parser.error('--verify-lowered requires a native code-producing mode')
    if (args.unjudged or args.development or args.heap) and not args.target:
        parser.error('--unjudged, --development and --heap require --target')
    if args.update and args.mode != 'ordinary':
        parser.error('--update requires ordinary mode')
    if args.target:
        if args.mode != 'written-static':
            parser.error('--target needs written-static')
        if args.target == case_files.HOST:
            if 'KOVA_INTERNAL_RUNNER' in os.environ:
                parser.error('native target does not take a runner')
        elif not os.environ.get('KOVA_INTERNAL_RUNNER'):
            parser.error('cross target needs KOVA_INTERNAL_RUNNER')
    if args.jobs < 1:
        parser.error('need at least one job')
    # Only the runner selects the comparison: neither the warm-up nor a case's own commands get its switch.
    packs = os.environ.pop('KOVA_INTERNAL_STD_PACK_DIFF', None) is not None
    if packs and args.mode != 'check':
        parser.error('KOVA_INTERNAL_STD_PACK_DIFF requires a separate check pass')
    if 'KOVA_CASE_TRACE' in os.environ:
        parser.error('KOVA_CASE_TRACE requests a different pass, not a focused pass')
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
    worker_failed = False
    missing_runtimes = []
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

        run = Run(kova, shared, args.mode, packs, args.target, args.update, args.verify_lowered, args.unjudged,
                  args.development, args.heap, args.worker_seed)
        for case, result in case_watch.guarded(args.jobs, cases, run):
            if result is None:
                worker_failed = True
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
            if 'missing_runtime' in row:
                missing_runtimes.append(f'{case.name} ({row["missing_runtime"]})')
            skipped += message.startswith('skip ')
            declined += args.mode == 'release-compile' and row['status'] == 'decline'
            failed += row['status'] == 'fail'
            print(json.dumps(row, separators=(',', ':')), file=report)
    if missing_runtimes:
        print(f'std pack: {len(missing_runtimes)} skipped for missing runtime: ' + ', '.join(sorted(missing_runtimes)))
    if skipped:
        print(f'cases: {skipped} case(s) skipped for missing prerequisites, named above')
    scope = f'{len(names)} cases'
    if args.filter and not args.update:
        scope = f'{len(names)} of {len(paths)} cases (filter: {args.filter})'
    prefix = '' if args.mode == 'ordinary' else (args.target or args.mode) + ' '
    print(f'{prefix}cases: {scope}, {failed + declined} failed')
    if written and not args.unjudged:
        print(*written_cases.summary(details, args.target), sep='\n')
    # A target exception can admit a failing program, never a lost worker.
    if args.target and worker_failed:
        return 2
    return 125 if declined else int(bool(failed))


if __name__ == '__main__':
    sys.exit(main())
