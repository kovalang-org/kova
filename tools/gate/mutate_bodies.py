"""Compare checkers on scratch sources only. Never run a mutated program.

Build compiler/cmd/mutation_spans, then from the source root run:
  tools/heavy.sh cases -- python3 tools/gate/mutate_bodies.py KOVA SPANS OUT
Use --held-out for whole compiler builds, --probes for targeted insertions.
"""

import argparse
from collections import Counter, defaultdict
from dataclasses import asdict
import hashlib
import json
import os
from pathlib import Path
import random
import re
import shutil
import subprocess

from checker_compare import compiler_env
from checker_records import REVIEWED, read


CASES = {
    'memory': 'borrows moves move_fields mut_forms own_forms mem views let_once '
              'partial_moves_wide array_owner_items nested_partial_move_refill cleanup_loop_exhausted',
    'errors': 'try_forms try_field_move optionals narrowing narrowed_chains narrowed_result_error',
    'control-flow': 'guards loops for_forms match_forms branch_let_guards',
    'expressions': 'arith typed_locals typed_literals vars body_integer_arithmetic structs',
    'effects': 'fs_lock fs_lock_try',
}


def standalone(path, package):
    shutil.copytree(path, package / 'src')
    (package / 'kova.toml').write_text('name = "sample"\nversion = "0.1.0"\n')


def subjects(root):
    shutil.copytree('compiler', root / 'compiler', ignore=shutil.ignore_patterns('kova-out'))
    for mod in ('lexer', 'diag', 'ast'):
        yield 'compiler', root / 'compiler', 'src/' + mod
    for mod in ('ascii', 'hex', 'radix', 'path'):
        package = root / 'std' / mod
        standalone('lib/std/' + mod, package)
        yield 'std', package, 'src'
    for family, cases in CASES.items():
        for case in cases.split():
            path = Path('tests/cases') / family / case
            if (path / 'kova.toml').exists():
                shutil.copytree(path, root / path)
            else:
                standalone(path, root / path)
            yield 'cases', root / path, 'src'


def edits(src, rows):
    """Edit only reported nodes. Offsets refer to original UTF-8 bytes."""
    moves = [(a, b) for kind, (a, b, *_) in rows if kind == 'own']
    for kind, offsets in rows:
        a, b = offsets[:2]
        text = src[a:b]
        if kind == 'args':
            args = list(zip(offsets[::2], offsets[1::2]))
            for (i, j), (k, m) in zip(args, args[1:]):
                yield 'swap', i, m, src[k:m] + src[j:k] + src[i:j]
            mutable = [(i, j) for i, j in args if src[i:j].startswith(b'mut ')]
            if mutable:
                i, j = mutable[0]
                k, m = mutable[1] if len(mutable) > 1 else next(x for x in args if x != (i, j))
                yield 'alias_mut' if len(mutable) > 1 else 'second_mut', k, m, src[i:j]
        elif kind in ('local', 'stmt'):
            yield 'delete', a, b, b''
            if kind == 'local':
                if text[:4] in (b'let ', b'var '):
                    yield 'binding', a, a + 3, b'let' if text.startswith(b'var') else b'var'
            else:
                yield 'duplicate', a, b, text + b'\n' + text
            for i, j in moves:
                if a <= i < j <= b and re.fullmatch(rb'own [a-z_]\w*(?:\.\w+)*', src[i:j]):
                    yield 'after_move', a, b, text + b'\nlet moved_again = ' + src[i:j]
        elif kind in ('mut', 'own', 'try') and text.startswith(kind.encode() + b' '):
            yield 'remove_' + kind, a, a + 4, b''
        elif kind == 'type':
            yield 'annotation', a, b, b'bool' if text != b'bool' else b'String'
            if re.fullmatch(rb'[ui](?:8|16|32|64|size)', text):
                yield 'width', a, b, text[:1] + (b'64' if text[1:] == b'8' else b'8')
        elif kind == 'int':
            yield 'overflow', a, b, b'18446744073709551615'
        elif kind == 'binary':
            op = src[b:b + 2]
            if op in (b'==', b'!=') and src[b + 2:offsets[2]].strip() == b'null':
                yield 'guard', b, b + 2, b'!=' if op == b'==' else b'=='
        elif kind == 'hold':
            yield 'drop_hold', a, offsets[2] + 1, src[b + 1:offsets[2]]
        elif kind == 'loop':
            for node, points in rows:
                if node == 'stmt' and a < points[0] < points[1] <= b:
                    yield 'after_loop', b + 1, b + 1, b'\n' + src[points[0]:points[1]]


def probes(args, root, section):
    seed, edits = section.split('\n---\n')
    name, source = seed.split('\n', 1)
    package = root / name
    header, _, source = source.rpartition('\n---c.h---\n')
    file = 'src/probe.test.kova' if source.startswith('test ') else 'src/probe.kova'
    path = package / file
    path.parent.mkdir(parents=True)
    (package / 'kova.toml').write_text('name = "sample"\nversion = "0.1.0"\n')
    if header:
        (package / 'c.h').write_text(header + '\n')
    path.write_text(source + '\n')
    code, jobs, output = baseline(args, package, 'src')
    src = path.read_bytes()
    targets = [j for j in jobs if j.location[0] == file]
    diagnostics = [line for line in output.splitlines() if not line.startswith(b'formatted  ')]
    if code or diagnostics or not targets:
        raise ValueError(f'{name}: {jobs}\n{output.decode()}')
    job = min(targets, key=lambda j: j.location[1])
    start = job.location[1]
    assert src[start:start + 1] == b'{'
    for edit in edits.splitlines():
        yield dict(package=name, file=job.location[0], target='src', start=start, end=job.location[2],
                   op='insert', original_reason=job.reason, digest=hashlib.sha256(src).hexdigest(),
                   a=start + 1, b=start + 1, text='\n' + edit.replace('\\n', '\n') + '\n')


def check(args, package, target):
    log = args.out / 'current.tsv'
    log.write_bytes(b'')
    command = ['build', '--out-dir=bin', target] if args.held_out else ['check', '--no-cache', target]
    run = subprocess.run([args.kova, *command], cwd=package,
                         env=dict(os.environ, KOVA_CHECKER='compare', KOVA_CHECKER_DIFF=str(log), KOVA_CACHE='0'),
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=300)
    if run.returncode not in (0, 1):
        raise RuntimeError(run.stdout.decode(errors='replace'))
    return run.returncode, list(read(log)), run.stdout


def baseline(args, package, target):
    code, jobs, output = check(args, package, target)
    if any(j.kind != 'body' for j in jobs) or not code and not jobs:
        raise ValueError(f'{package}/{target}: missing or divergent baseline; see current.tsv')
    return code, jobs, output


def candidates(args, root, package, target, name, blocks):
    path = package / name
    rows = []
    for line in subprocess.check_output([args.spans, path]).splitlines():
        node, *points = line.split()
        rows.append((node.decode(), list(map(int, points))))
    src = path.read_bytes()
    digest = hashlib.sha256(src).hexdigest()
    blocks = [(j.location[1:], j) for j in blocks]
    for op, a, b, replacement in edits(src, rows):
        if replacement == src[a:b] or not 0 <= a <= b <= len(src):
            continue
        matches = [j for (lo, hi), j in blocks if lo < a and b <= hi]
        if len(matches) == 1:
            job = matches[0]
            yield dict(package=str(package.relative_to(root)), target=target, file=name, digest=digest,
                       start=job.location[1], end=job.location[2], original_reason=job.reason,
                       op=op, a=a, b=b, text=replacement.decode())


def generate(args, root):
    rng = random.Random(args.seed)
    groups = defaultdict(list)
    for source, package, target in subjects(root):
        code, jobs, output = baseline(args, package, target)
        if code:
            raise ValueError(f'{package}/{target}: {output[:500]}')
        for path in sorted((package / target).glob('*.kova')):
            name = path.relative_to(package).as_posix()
            blocks = [j for j in jobs if j.location[0] == name]
            if blocks:
                for edit in candidates(args, root, package, target, name, blocks):
                    groups[source, edit['op']].append(edit)
    for _, choices in sorted(groups.items()):
        rng.shuffle(choices)
        seen = set()
        for edit in sorted(choices, key=lambda x: x['original_reason'] != 0):
            body = edit['package'], edit['file'], edit['start']
            if body not in seen:
                yield [edit]
                seen.add(body)
                if len(seen) >= args.limit:
                    break


def held_out(args, root):
    # One edit per file: formatting cannot move another edit's target. Prefer
    # accepted bodies but still sample declines while coverage is small.
    rng = random.Random(args.seed)
    package = root / 'compiler'
    shutil.copytree(args.subject, package, ignore=shutil.ignore_patterns('kova-out'))
    code, jobs, output = baseline(args, package, 'cmd/kova')
    if code:
        raise ValueError(output[-1000:])
    files = defaultdict(list)
    for job in jobs:
        name = job.location[0]
        if name.startswith('src/') and not name.startswith(('src/lexer/', 'src/diag/', 'src/ast/')):
            files[name].append(job)
    rounds = [[] for _ in range(args.rounds)]
    for name, blocks in sorted(files.items()):
        groups = defaultdict(list)
        for edit in candidates(args, root, package, 'cmd/kova', name, blocks):
            groups[edit['op']].append(edit)
        seen = set()
        order = list(range(len(rounds)))
        rng.shuffle(order)
        for index in order:
            if not groups:
                break
            op = rng.choice(list(groups))
            options = groups[op]
            fresh = [e for e in options if e['start'] not in seen] or options
            edit = rng.choice([e for e in fresh if not e['original_reason']] or fresh)
            options.remove(edit)
            if not options:
                del groups[op]
            seen.add(edit['start'])
            rounds[index].append(edit)
    return rounds


def matched(edit, src, formatted, locations):
    # The compiler formats before checking. Match both braces and require
    # identical bytes outside them; distinct instances may share a location.
    start = edit['start']
    end = edit['end'] + len(formatted) - len(src)
    if not formatted.startswith(src[:start + 1]) or not formatted.endswith(src[edit['end']:]):
        return []
    return locations.get((edit['file'], start, end), [])


def run(args, root, changes, label):
    package = (root / changes[0]['package']).resolve()
    target = changes[0]['target']
    if not package.is_relative_to(root) or not (package / target).resolve().is_relative_to(package):
        raise ValueError('not a scratch package')
    original = {}
    try:
        for edit in changes:
            path = (package / edit['file']).resolve()
            if not path.is_relative_to(package) or path.suffix != '.kova' or path in original:
                raise ValueError(f'not a distinct scratch source: {path}')
            src = original[path] = path.read_bytes()
            if hashlib.sha256(src).hexdigest() != edit['digest']:
                raise ValueError(f'source changed: {path}')
            path.write_bytes(src[:edit['a']] + edit['text'].encode() + src[edit['b']:])
        code, records, output = check(args, package, target)
        locations = defaultdict(list)
        diffs = []
        for r in records:
            locations[r.location].append(r)
            if r.kind != 'body':
                diffs.append(r)
        results = []
        for edit in changes:
            path = (package / edit['file']).resolve()
            hits = matched(edit, original[path], path.read_bytes(), locations)
            jobs = [r for r in hits if r.kind == 'body']
            status = jobs[0].detail if len(jobs) == 1 else 'unmatched'
            if len(jobs) == 1 and any(r.kind != 'body' for r in hits):
                status = next(r.kind for r in hits if r.kind != 'body')
            results.append(dict(status=status, hits=[asdict(r) for r in hits]))
        if diffs or not args.held_out and results[0]['status'] == 'unmatched':
            folder = args.out / label
            folder.mkdir()
            for path in original:
                saved = folder / path.relative_to(package)
                saved.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(path, saved)
            (folder / 'diagnostics.txt').write_bytes(output)
            shutil.copyfile(args.out / 'current.tsv', folder / 'records.tsv')
        return dict(label=label, exit=code, results=results, differences=[asdict(r) for r in diffs])
    finally:
        for path, src in original.items():
            path.write_bytes(src)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ('kova', 'spans', 'out'):
        parser.add_argument(name, type=Path)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument('--held-out', action='store_true')
    mode.add_argument('--probes', action='store_true')
    mode.add_argument('--manifest', type=Path, help='replay ordinary single-edit checks')
    parser.add_argument('--subject', type=Path, default=Path('compiler'), help='compiler sources for --held-out')
    parser.add_argument('--seed', type=int)
    parser.add_argument('--limit', type=int, default=48, help='bodies per operator per source class')
    parser.add_argument('--rounds', type=int, default=20)
    args = parser.parse_args()
    if args.limit < 1 or args.rounds < 1:
        parser.error('limit and rounds must be positive')
    if args.held_out:
        os.environ.update(compiler_env())
    if args.seed is None:
        args.seed = 6871 if args.held_out else 501
    args.out = args.out.resolve()
    args.kova = args.kova.resolve(strict=True)
    args.out.mkdir()
    root = args.out / 'sources'
    if args.manifest:
        list(subjects(root))
        groups = [[json.loads(line)] for line in args.manifest.read_text().splitlines()]
    elif args.probes:
        sections = Path(__file__).with_name('refusal_seeds.txt').read_text().strip().split('\n\n')
        groups = [[edit] for section in sections for edit in probes(args, root, section)]
    elif args.held_out:
        groups = held_out(args, root)
    else:
        groups = list(generate(args, root))
    if not groups or not all(groups):
        raise ValueError('no mutations; check source names and comparison mode')
    counts = Counter()
    differences = Counter()
    with (args.out / 'manifest.jsonl').open('w') as manifest, (args.out / 'results.jsonl').open('w') as log:
        pending = [(str(i), edits) for i, edits in enumerate(groups, 1)]
        for label, changes in pending:
            print(json.dumps(changes if args.held_out else changes[0]), file=manifest, flush=True)
            result = run(args, root, changes, label)
            print(json.dumps(result), file=log, flush=True)
            counts.update(r['status'] for r in result['results'])
            for diff in result['differences']:
                differences[diff['kind'], diff['family']] += 1
                print(label, diff['kind'], diff['family'], diff['key'], flush=True)
            if args.held_out:
                print(label, len(changes), counts, flush=True)
                if result['differences'] and len(changes) > 1:
                    for i, r in enumerate(result['results']):
                        if any(h['kind'] != 'body' for h in r['hits']):
                            pending.append((f'{label}-{i}', [changes[i]]))
    print('edits:', counts, 'all job differences:', differences)
    if counts['unmatched'] == counts.total():
        raise ValueError('no matching records')
    # A mutant has no reviewed row to list. Its first error still has to match in code and place.
    return int(any(kind not in REVIEWED for kind, _ in differences))


if __name__ == '__main__':
    raise SystemExit(main())
