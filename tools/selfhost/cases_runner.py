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

from compare import difference, first_difference, fragments
import oracle
import reference_cache
from routing import command_ratchet

X86_LINUX = sys.platform == 'linux' and os.uname().machine == 'x86_64'
COMMANDS = ('check', 'build', 'run', 'test')
VERDICTS = ('equal', 'unported', 'differs', 'reference-only skip')
# Inventories of the files an action leaves: its workspace, private $TMPDIR and build directory.
FILES = ('workspace/', 'scratch/', 'files/')
BOOTSTRAP_STD = ('KOVA_SELFHOST_STD_SOURCE', 'KOVA_SELFHOST_STD_PREFIX')
BOOTSTRAP_PATHS = (*BOOTSTRAP_STD, 'KOVA_SELFHOST_RUNTIME_BIN')
BOOTSTRAP_ID = 'KOVA_SELFHOST_RUNTIME_ID'
ERROR = re.compile(rb'(?:[^\n]+:\d+:\d+: )?error\[([\w-]+)\]: ([^\r\n]+)')
REFUSAL = re.compile(rb'^(?:unported:|(?:[^\n]+:\d+:\d+: )?error\[unported\])', re.MULTILINE)
CRASH = re.compile(rb'^(?:thread \d+ )?panic:|^Aborted(?: \(core dumped\))?$|this is a bug in kova: please report',
                   re.MULTILINE)


@dataclass
class Action:
    argv: list
    fields: dict
    skip: str = ''
    trace: Path | None = None


def actions(path, lane_root=None, *, checks_only=False):
    """Keys are command, fixture label, occurrence (for repeated format passes)."""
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
        if len(argv) < 2 or argv[0] != '<kova>' or argv[1] not in COMMANDS:
            raise ValueError('not a compiler action')
        if checks_only and argv[1] != 'check':
            continue
        label = (action / 'label').read_text()
        key = (argv[1], label)
        seen[key] += 1
        skip_file = action / 'skip'
        skip = skip_file.read_text() if skip_file.exists() else ''
        fields = {}
        if not skip:
            fields = {stream: portable((action / stream).read_bytes()) for stream in ('exit', 'stdout', 'stderr')}
            fields['stderr'] = oracle.action_stderr(path.name, argv[1], fields['stderr'])
            if not checks_only:
                for name in ('tty', 'redirect'):
                    if (action / name).exists():
                        fields[name] = (action / name).read_bytes()
                subdirs = ('workspace', 'scratch', 'files') if argv[1] == 'build' else ('workspace', 'scratch')
                for sub in subdirs:
                    if not (action / sub).is_dir():
                        raise ValueError(f'missing {sub} inventory for {argv[1]}')
                    fields.update((f'{sub}/{name}', value) for name, value in oracle.inventory(action / sub))
        result[(*key, seen[key])] = Action(argv, fields, skip, action)
    return result


def unported(fields):
    if fields['exit'] == b'3':
        # Thin check refuses the whole attempt, with no result on stdout. A terminal
        # run shows both streams as one, on stdout, with CRLF line ends.
        if 'tty' in fields:
            line = fields['stdout'].removesuffix(b'\r\n')
        elif fields['stdout']:
            return ''
        else:
            line = fields['stderr'].removesuffix(b'\n')
        reason, _, site = line.removeprefix(b'unported: ').rpartition(b' at ')
        if line.startswith(b'unported: ') and not (b'\n' in line or b'\r' in line) and reason.strip() and site.strip():
            return reason.decode(errors='replace')
        return ''
    if fields['exit'] not in (b'1', b'125'):
        return ''
    for stream in ('stderr', 'stdout'):
        for line in fields[stream].splitlines():
            if match := ERROR.fullmatch(line):
                return match[2].decode(errors='replace') if match[1] == b'unported' else ''
    return ''


def checked_rows(data):
    # Cache admission and its random containment sample aren't checked output.
    if not data.startswith(b'checked-bodies\t3\n'):
        raise ValueError('missing checked-bodies version 3 header')
    if not data.endswith(b'\n'):
        raise ValueError('truncated checked-body receipt')
    return b''.join(line for line in data.splitlines(keepends=True) if not line.startswith((b'world\t', b'cache\t')))


def dev_image(argv):
    options = argv[2:argv.index('--') if '--' in argv else None]
    return argv[1] != 'check' and not any(
        arg in ('--release', '--sanitize') or arg.startswith(('--sanitize=', '--target=')) for arg in options)


def missing_rows(data):
    return re.fullmatch(rb'receipt unported: zig:[\w./-]+\.zig:[\w.]+\n', data)


def evidence(reference, candidate):
    left, right = reference.trace, candidate.trace
    if left is None and right is None:
        return 'equal', '', ''
    gap = None
    written = any(name.startswith('files/') and isinstance(value, Path) for name, value in reference.fields.items())
    if dev_image(reference.argv) and not written:
        try:
            expected = fragments((left / 'hashes').read_bytes())
            if (right / 'hashes').is_file():
                key, delta = first_difference(expected, fragments((right / 'hashes').read_bytes()))
                if key:
                    return 'differs', 'bytes', f'{key}: {delta}'
            else:
                gap = 'unported', 'bytes', 'candidate lacks fragment dump'
        except (ValueError, OSError) as error:
            return 'differs', 'bytes', str(error)
    try:
        rows = checked_rows((left / 'bodies.tsv').read_bytes())
        if not (right / 'bodies.tsv').is_file():
            if gap:
                return 'unported', 'bytes', 'candidate lacks fragment and checked-body dumps'
            return 'unported', 'rows', 'candidate lacks checked-body dump'
        data = (right / 'bodies.tsv').read_bytes()
        if missing_rows(data):
            return 'unported', 'bytes' if gap else 'rows', data.decode().rstrip()
        if delta := difference(rows, checked_rows(data)):
            return 'differs', 'rows', delta
    except (ValueError, OSError) as error:
        return 'differs', 'rows', str(error)
    return gap or ('equal', '', '')


# On the second check Zig replays a summary. Kova's unchanged_job() deliberately
# excludes bodies that create types: replay cannot restore the new array type.
# Pin both complete observations; even convergence needs a new review.
WARM_ARRAY = ('absent', 'memory/dev_array_init_stack', 'check', 'format check', 2)


def warm_array_pin(side):
    return Path(__file__).with_name(f'dev_array_init_stack.{side}.tsv').read_bytes()


def warm_array_rows(reference, candidate):
    for side, action in (('zig', reference), ('kova', candidate)):
        if action.trace is None:
            return 'differs', 'rows', f'{side}: missing trace'
        try:
            expected = warm_array_pin(side)
            actual = checked_rows((action.trace / 'bodies.tsv').read_bytes())
        except (OSError, ValueError) as error:
            return 'differs', 'rows', f'{side}: {error}'
        if delta := difference(expected, actual):
            return 'differs', 'rows', f'{side}: {delta}'
    return 'equal', '', ''


def classify(reference, candidate, windows, *, warm_array=False):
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
        return warm_array_rows(reference, candidate) if warm_array else evidence(reference, candidate)
    if reason := unported(candidate.fields):
        return 'unported', '', reason
    if candidate.argv[1] == 'check' and candidate.fields['exit'] == b'3':
        if output := candidate.fields['stdout']:
            return 'differs', 'stdout', f'partial result with exit 3: {output[:480]!r}'
        stderr = candidate.fields['stderr']
        return 'differs', 'stderr', f'expected a single refusal with exit 3, got {stderr[:480]!r}'
    if stream.startswith('files/') and dev_image(reference.argv):
        return 'differs', 'bytes', f'{stream}: {delta}'
    return 'differs', stream, delta


def compare_cases(paths, artifacts, lane, *, ratchet=False):
    (left, lskip, lw), (right, rskip, rw) = [json.loads((p / 'summary.json').read_text()) for p in artifacts]
    if left.keys() != right.keys() or left.keys() != {p.name for p in paths}:
        raise ValueError('case report does not cover the selected cases on both sides')
    for path in paths:
        name = path.name
        case = path.relative_to(oracle.CASES).as_posix()
        prefix = (lane, case)
        if (left[name] == right[name] == 'not-run' and name in lskip and lskip[name] == rskip.get(name)
                and not any((p / name).exists() for p in artifacts)):
            yield (*prefix, 'case', '', 0, 'reference-only skip', '', lskip[name], False)
            continue
        try:
            if left[name] != 'pass' or right[name] != 'pass':
                raise ValueError(f'case worker did not finish: reference {left[name]}, candidate {right[name]}')
            trace = artifacts[0] / name
            cache_info = trace / 'cache.json'
            root, window = json.loads(cache_info.read_text()) if cache_info.exists() else (artifacts[0].parent, lw)
            a, b = actions(trace, root), actions(artifacts[1] / name, artifacts[1].parent)
        except (OSError, ValueError) as error:
            yield (*prefix, 'case', '', 0, 'differs', 'trace', str(error), False)
            continue
        if [key for key in a if key in b] != [key for key in b if key in a]:
            # Do not pass ratchet rows from a trace whose preceding actions were reordered.
            yield (*prefix, 'case', '', 0, 'differs', 'action order', 'compiler actions reordered', False)
            continue
        yield from case_rows(prefix, a, b, (window, rw), ratchet=ratchet)


def files(action, kinds=FILES):
    return {k: v for k, v in action.fields.items() if k.startswith(kinds)} if action and action.fields else None


def streams(action):
    return {k: v for k, v in action.fields.items() if not k.startswith(FILES)}


def changed_files(reference, candidate, windows):
    return [k for k in dict.fromkeys((*reference, *candidate))
            if k not in reference or k not in candidate or difference(reference[k], candidate[k], windows, key=k)]


def case_rows(prefix, a, b, windows, *, ratchet=False):
    # A refused candidate action leaves the copy as it was, while the reference's may
    # edit it (`check --apply`). Until both sides' copies agree again, a later action
    # starts from other files: its difference says nothing about the candidate.
    # Likewise a refused action never writes the scratch file a later action reads.
    drift, refused, ran = '', '', None
    # Files the reference's action wrote where the candidate refused it. A later action
    # that differs only in such files, while they still differ, repeats that refusal.
    produced, written = {}, None
    for key in dict.fromkeys((*a, *b)):
        reference, candidate = a.get(key), b.get(key)
        verdict = classify(reference, candidate, windows, warm_array=ratchet and (*prefix, *key) == WARM_ARRAY)
        if refused and verdict[2] == 'missing input from a prior action':
            verdict = 'unported', '', f'input not written by the refused `{refused}`'
        # Missing recorder support does not block subsequent commands.
        blocked = verdict[0] == 'unported' and not verdict[1]
        if blocked:
            refused = key[1]
        # A skipped candidate action ran nothing and kept the files it had.
        ran = candidate if candidate and not candidate.skip else ran
        candidate_files, reference_files = files(ran, 'workspace/'), files(reference, 'workspace/')
        apart = None if candidate_files is None or reference_files is None else bool(
            first_difference(reference_files, candidate_files)[0])
        if drift and verdict[0] == 'differs' and apart is not False:
            verdict = 'unported', '', f'files edited by the refused `{drift}`'
            blocked = True
        if apart is not None:
            drift = (drift or key[1]) if apart and (drift or blocked) else ''
        after = files(reference)
        # Before its first action, the reference's files are those of a candidate that ran.
        before, written = written if written is not None else files(ran), after if after is not None else written
        if blocked and after is not None and before is not None:
            produced.update((k, key[1]) for k in changed_files(after, before, windows) if k not in produced)
        if after is not None and files(ran) is not None:
            changed = changed_files(after, files(ran), windows)
            if (verdict[0] == 'differs' and candidate is ran and changed and all(k in produced for k in changed)
                    and not first_difference(streams(reference), streams(candidate), windows)[0]):
                observed = evidence(reference, candidate)
                verdict = observed if observed[0] == 'differs' else (
                    'unported', '', f'files not written by the refused `{produced[changed[0]]}`')
            produced = {k: v for k, v in produced.items() if k in changed}
        same_streams = bool(reference and candidate and not reference.skip and not candidate.skip
                            and reference.argv == candidate.argv and streams(reference) == streams(candidate))
        yield (*prefix, *key, *verdict, same_streams)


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
        reasons = Counter(row[7] for row in selected if row[5] == 'unported')
        if reasons:
            text += ['', 'Top unported reasons:', '',
                     *(f'- {n}: {reason}' for reason, n in sorted(reasons.items(), key=lambda r: (-r[1], r[0]))[:15])]
    output.write_text('\n'.join(text) + '\n', encoding='utf-8')


def ratchet_failures(entries, rows):
    by_key = {row[1:5]: row[5:8] for row in rows}
    for key in sorted(entries):
        verdict, stream, detail = by_key.get(key, ('missing', '', 'no action receipt'))
        # This ratchet pins command behavior, not recorder availability. A
        # rows gap requires all command fields to agree; changed rows fail.
        if verdict != 'equal' and (verdict, stream) != ('unported', 'rows'):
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
    if (status in (b'3', b'125') or any(REFUSAL.search(stream) for stream in output)) and not unported(fields):
        return f'malformed check refusal (exit {status.decode()}): {output[1][:480]!r}'
    return ''


def check_receipts(paths, receipt, inventory=None):
    if X86_LINUX:
        from check_qualification import validate
        count, _ = validate(paths, receipt, inventory=bool(inventory))
        return count, []
    statuses, skips, _ = json.loads((receipt / 'summary.json').read_text())
    if statuses.keys() != {p.name for p in paths}:
        raise ValueError('check report does not cover its selected cases')
    count, failures, skipped = 0, [], 0
    for path in paths:
        name = path.name
        if statuses[name] == 'not-run' and skips.get(name) and not (receipt / name).exists():
            skipped += 1
            if inventory:
                print(f'skip {name}: {skips[name]}')
            continue
        if statuses[name] != 'pass':
            failures.append(f'{name}: check worker did not finish: {statuses[name]}')
            continue
        for (_, label, occurrence), action in actions(receipt / name, checks_only=True).items():
            count += 1
            if problem := action.skip or check_health(action.fields, inventory):
                failures.append(f'{name}: {label} #{occurrence}: {problem}')
    if inventory:
        print(f'check inventory: {len(paths)} cases, {skipped} skipped, {count} actions')
    return count, failures


def inventory_reader():
    if X86_LINUX or Path(__file__).with_name('check_inventory.py').is_file():
        from check_inventory import refusal_records
        return refusal_records
    return None


def candidate_checks(args, paths, base, runner, std, inventory):
    if not paths:
        return 0, []
    extra = {**std, 'KOVA_CASE_TRACE_COMMANDS': 'check'}
    if inventory:
        extra['KOVA_SELFHOST_INVENTORY'] = '/dev/stderr'
    print(f'candidate only: {len(paths)} cases ({args.jobs} workers{", inventory" if inventory else ""})', flush=True)
    exe = oracle.install(args.candidate, base / 'check-bin', sidecars=False)
    receipt = base / 'checks'
    oracle.collect(exe, base, oracle.case_observer(runner, paths, args.jobs, 'command', extra), receipt)
    return check_receipts(paths, receipt, inventory)


def record(side):
    side.exe = shutil.copy2(reference_cache.RECORDER, side.runtime / 'record')


def bootstrap_inputs():
    # Only the candidate uses these explicit bootstrap inputs. The reference
    # discovers std and the runtime from its own install.
    candidate_inputs = {key: str(Path(os.environ[key]).resolve(strict=True)) for key in BOOTSTRAP_PATHS if key in os.environ}
    if BOOTSTRAP_ID in os.environ:
        candidate_inputs[BOOTSTRAP_ID] = os.environ[BOOTSTRAP_ID]
    return candidate_inputs


def sweep(args, paths, health_paths=None):
    started = time.monotonic()
    rows, failures = [], []
    checks = 0
    candidate_inputs = bootstrap_inputs()
    os.umask(0o022)
    for path in health_paths if health_paths is not None else paths:
        oracle.require_local_links(path)
    with reference_cache.lease(args.reference_cache), tempfile.TemporaryDirectory(
            prefix='kova-command-', dir=args.scratch) as work:
        base = Path(work).resolve()
        if health_paths is not None and X86_LINUX:
            # Check the same pinned inputs in every mode. The live comparison
            # still takes all expected results and decisions from its reference.
            import check_baseline
            check_baseline.load(base)
        runner = base / 'cases'
        shutil.copy2(args.runner.resolve(strict=True), runner)
        for sidecars in oracle.std_lanes(args.sidecars) if paths else ():
            lane = 'installed' if sidecars else 'absent'
            root = base / lane
            root.mkdir()
            # Verify Zig actually uses the requested std route. Partial compilers do not
            # implement the recorder hooks; their install is staged with the same policy.
            reference = oracle.install(args.reference, root / 'probe-bin', sidecars)
            # Checkout provenance is not an input to these compiler actions.
            (reference.parent / 'kova-runtime/commit').unlink(missing_ok=True)
            exe = root / 'active/bin/kova'
            cached_reference(args, paths, lane, sidecars, root, runner, reference, exe)
            if health_paths is not None and X86_LINUX:
                check_receipts(paths, root / 'receipts-0')
            if reference.parent.exists():
                shutil.rmtree(reference.parent)

            def observe(side, i):
                oracle.install(args.candidate, exe.parent, sidecars)
                record(side)
                print(f'{lane}: candidate, {len(paths)} cases ({args.jobs} workers)', flush=True)
                oracle.case_observer(runner, paths, args.jobs, 'command', {
                    **candidate_inputs, 'KOVA_CASE_TRACE_COMMANDS': args.candidate_commands,
                    'KOVA_CASE_TRACE_REFERENCE': str(root / 'receipts-0'),
                })(side, i)

            oracle.collect(exe, root, observe, root / 'receipts-1')
            rows.extend(compare_cases(paths, [root / 'receipts-0', root / 'receipts-1'], lane, ratchet=args.ratchet))
            if health_paths is not None:
                checks, failures = check_receipts(paths, root / 'receipts-1')
            shutil.rmtree(root)
        if health_paths is not None:
            # Inventory checks can continue past a refusal that stopped the parity check.
            # Without inventory, the plain checks already made in the parity pass suffice.
            inventory = inventory_reader()
            remaining = health_paths if inventory else sorted(set(health_paths) - set(paths))
            count, problems = candidate_checks(args, remaining, base, runner, candidate_inputs, inventory)
            checks = count if inventory else checks + count
            failures.extend(problems)
            if not checks:
                failures.append('no observed check actions')
            print(f'check no-crash: {checks} actions, {len(failures)} failures', flush=True)
    return rows, failures, time.monotonic() - started


def cached_reference(args, paths, lane, sidecars, root, runner, reference, exe):
    commands = ','.join(COMMANDS)
    cache = reference_cache.ReferenceCache(args.reference_cache, reference, runner, sidecars, commands)
    entries = {path: cache.entry(path) for path in paths}
    with cache.capture(entries.values()):
        missing = [path for path, entry in entries.items() if not entry.is_dir()]
        receipts = root / 'receipts-0'
        if missing:
            oracle.check_installed(sidecars, [reference], root)
            print(f'{lane}: reference, {len(missing)} misses, {len(entries) - len(missing)} hits ({args.jobs} workers)', flush=True)

            def observe(side, i):
                reference.parent.rename(exe.parent)
                record(side)
                oracle.case_observer(runner, missing, args.jobs, 'command', {'KOVA_CASE_TRACE_COMMANDS': commands})(side, i)

            oracle.collect(exe, root, observe, receipts)
            statuses, skips, window = json.loads((receipts / 'summary.json').read_text())
            if statuses.keys() != {p.name for p in missing}:
                raise ValueError('reference report does not cover its selected cases')
            for path in missing:
                trace = receipts / path.name
                if statuses[path.name] != 'pass' or cache.entry(path) != entries[path]:
                    continue
                try:
                    observed = actions(trace)
                    files = (value for action in observed.values() for name, value in action.fields.items()
                             if '/' in name or name == 'redirect')
                    if reference_cache.relocatable(files, root):
                        reference_cache.publish(entries[path], trace, root, window)
                except (OSError, ValueError) as error:
                    print(f'{path.name}: not cached: {error}', file=sys.stderr)
        else:
            print(f'{lane}: reference, {len(entries)} hits', flush=True)
            receipts.mkdir()
            statuses, skips, window = {}, {}, [0, 0]
    for path, entry in entries.items():
        if path.name not in statuses:
            os.utime(entry)
            (receipts / path.name).symlink_to(entry, target_is_directory=True)
            statuses[path.name] = 'pass'
    (receipts / 'summary.json').write_text(json.dumps([statuses, skips, window]))


def case_paths(pattern):
    return sorted(p for p in oracle.CASES.glob('*/*') if p.is_dir() and pattern in p.relative_to(oracle.CASES).as_posix())


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('reference', type=Path, nargs='?')
    parser.add_argument('candidate', type=Path, nargs='?')
    parser.add_argument('--qualify', choices=('live-python', 'baseline-runner', 'baseline-python'),
                        help='cold check comparison; baseline modes take only the candidate positional path')
    parser.add_argument('--runner', type=Path, default=oracle.ROOT / 'zig-out/bin/cases')
    parser.add_argument('--candidate-commands', default=os.environ.get('KOVA_COMMAND_CANDIDATE_COMMANDS', ','.join(COMMANDS)),
                        help='comma-separated implemented commands')
    parser.add_argument('--sidecars', choices=('absent', 'installed', 'both'), default='absent')
    parser.add_argument('--jobs', type=int, choices=(1, 2, 3), default=3)
    selection = parser.add_mutually_exclusive_group()
    selection.add_argument('--filter', default='', help='substring of a case path')
    selection.add_argument('--cases', type=Path, help='file with one subject/case path per line')
    parser.add_argument('--reference-cache', type=Path, default=reference_cache.STORE, help='directory for reference traces')
    parser.add_argument('--output', type=Path, help='scoreboard Markdown path (TSV next to it)')
    parser.add_argument('--scratch', type=Path, default=reference_cache.STORE.parent)
    parser.add_argument('--ratchet', action='store_true', help='require the checked-in actions to stay equal')
    parser.add_argument('--no-crash', action='store_true', help='also check every candidate check for crashes')
    parser.add_argument('--delegated', action='store_true', help=argparse.SUPPRESS)
    args = parser.parse_args()
    ratchet = command_ratchet(oracle.ROOT) if args.ratchet else set()
    if args.ratchet and not ratchet and not args.no_crash and not args.qualify:
        print('command ratchet: empty')
        return 0
    if args.ratchet and (args.filter or args.cases or args.sidecars != 'absent'):
        parser.error('--ratchet uses exactly its listed cases and no std sidecars')
    if args.no_crash and (not args.ratchet or args.candidate_commands != 'check'):
        parser.error('--no-crash requires --ratchet and --candidate-commands=check')
    if args.qualify:
        if (not args.no_crash or not ratchet or any(key[1] != 'check' for key in ratchet)
                or not X86_LINUX):
            parser.error('--qualify requires the Linux x86-64 check-only ratchet and --no-crash')
        if args.qualify != 'live-python':
            if args.candidate:
                parser.error('baseline modes take only the candidate path')
            args.candidate, args.reference = args.reference, None
    elif not args.candidate and os.environ.get('KOVA_COMMAND_CANDIDATE'):
        args.candidate = Path(os.environ['KOVA_COMMAND_CANDIDATE'])
    if not args.candidate or (not args.reference and args.qualify in (None, 'live-python')):
        parser.error('reference and candidate compiler paths required (candidate may be set by KOVA_COMMAND_CANDIDATE)')
    if args.output and args.output.suffix != '.md':
        parser.error('--output must end in .md')
    if set(args.candidate_commands.split(',')) - set(COMMANDS):
        parser.error('--candidate-commands must list check, build, run or test')
    if args.reference:
        args.reference = args.reference.resolve(strict=True)
    args.candidate = args.candidate.resolve(strict=True)
    args.reference_cache = args.reference_cache.absolute()
    paths = case_paths(args.filter)
    health_paths = paths if args.no_crash else None
    if args.cases or args.ratchet:
        selected = ({line.strip() for line in args.cases.read_text().splitlines() if line.strip()}
                    if args.cases else {entry[0] for entry in ratchet})
        paths = [p for p in paths if p.relative_to(oracle.CASES).as_posix() in selected]
        if len(paths) != len(selected):
            parser.error('selection names a case that does not exist')
    # The cap stops ad hoc sweeps from holding a shared worker for minutes. The ratchet is the
    # fixed gate of `tools/test.py fast`: its selection is checked in, and its crash coverage is
    # every case by design, so it is never capped.
    count = len(health_paths if health_paths is not None else paths)
    if count > 300 and not args.ratchet and os.environ.get('KOVA_SELFHOST_SWEEP') != 'train':
        parser.error(f'{count} cases exceed the limit of 300; narrow the selection with --filter or --cases')
    if not (paths or health_paths) or any(len(group) != len({p.name for p in group}) for group in (paths, health_paths or [])):
        parser.error('select at least one case; case names must be unique')
    if not args.delegated and not os.environ.get('KOVA_HEAVY_TOKEN'):
        sys.path.insert(0, str(oracle.ROOT / 'tools'))
        from shared_host import SHARED_HOST
        if prefix := oracle.queue('cases', SHARED_HOST):
            return subprocess.call([*prefix, sys.executable, '-B', __file__, *sys.argv[1:], '--delegated'])
    if args.qualify:
        from check_qualification import qualify
        rows, failures, elapsed = qualify(args, paths, health_paths, ratchet)
    else:
        rows, failures, elapsed = sweep(args, paths, health_paths)
    if args.output or not args.ratchet:
        write_reports(args.output or Path('cases-scoreboard.md'), rows, elapsed)
    totals = Counter(row[5] for row in rows)
    counts = ', '.join(f'{totals[v]} {v}' for v in VERDICTS)
    print(f'command comparison: {len(paths)} cases, {counts}; {elapsed:.1f} s')
    if args.ratchet:
        problems = list(ratchet_failures(ratchet, rows))
        print(f'command ratchet: {len(ratchet)} keys, {len(problems)} failures')
        failures.extend(problems)
        for failure in failures:
            print(f'FAIL {failure}', file=sys.stderr)
        return int(bool(failures))
    return int(bool(totals['differs']) or not (totals['equal'] or totals['unported']))


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f'cases_runner: {error}')
