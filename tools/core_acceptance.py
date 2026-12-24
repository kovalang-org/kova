"""Run the shape probes in both tiers with independent assertions."""
from collections import Counter
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

from kova_output import without_package_banner
from source_layout import program_name, source_target

ROOT = Path(__file__).resolve().parents[1]
TIERS = ('dev', 'release')


def encode(key):
    return json.dumps(key, ensure_ascii=False, separators=(',', ':'), sort_keys=True)


def inventory(filters, root=ROOT):
    manifest = root / 'tools/core_acceptance.json'
    rows = [(name, source, 'default tests') for name, source in json.loads(manifest.read_text()).items()]
    rows += [
        ('try_place_read_receiver', 'native/try_place_read_receiver#main', 'written main'),
        ('try_place_read_receiver', 'native/try_place_read_receiver#asan', 'system-linked tests'),
        ('byte_text', 'strings/dev_core_byte_text#asan', 'system-linked tests'),
        ('map_views', 'native/dev_core_map_views', 'written main'),
        ('c_boundary', 'tools/core_cases/c_boundary', 'C host'),
    ]
    return [(name, source, kind, tier) for name, source, kind in rows
            if not filters or any(s in name or s in source for s in filters.split(','))
            for tier in TIERS]


def arguments(kind, tier):
    args = ['build', '--out-dir=.'] if kind in ('written main', 'C host') else ['test']
    args.append('--internal-verify-lowered')
    if tier == 'release':
        args.append('--release')
    if kind != 'C host':
        args.append('--sanitize' if kind == 'system-linked tests' else '--internal-checked-heap')
    return args


def launch(kova, directory, name, tier, kind):
    """Builds `name` as `kind` says in a fresh copy, then runs what it built: its
    tests, its program or a C host. The verdict and the route report."""
    path, _, _ = name.partition('#')
    if path.startswith('tools/core_cases/'):
        source = ROOT / path
    else:
        source = ROOT / 'tests/cases' / path
    work = directory / name.replace('/', '-')
    work.mkdir(parents=True)
    fixture = 'cc' if kind == 'C host' else 'clang' if kind == 'system-linked tests' else None
    if fixture and not shutil.which(fixture):
        return dict(action=kind, tier=tier, verdict='unavailable_tool', image=None)
    if not source.is_dir():
        return dict(action=kind, tier=tier, verdict='unavailable_root', image=None)
    artifact = program_name(source_target(source)) if kind == 'written main' else None
    # No fixture is ever rewritten, and no pass is taken from another run's cache.
    copy = work / source.name if not artifact else work / 'src-package' / source.name
    shutil.copytree(source, copy)
    routes = work / 'routes'
    routes.mkdir()
    env = dict(os.environ, KOVA_INTERNAL_BACKEND_REPORT=str(routes), KOVA_INTERNAL_REUSE='off', XDG_CACHE_HOME=str(work / 'cache'))
    image = None
    launched = False
    command = arguments(kind, tier)
    build = command[0] == 'build'
    try:
        result = subprocess.run([str(kova), *command, str(source_target(copy))],
                                cwd=work, env=env, capture_output=True, text=True, timeout=60)
        result.stderr = without_package_banner(result.stderr, copy, work)
        reports = list(routes.glob('*.jsonl'))
        image = json.loads(reports[0].read_text()) if len(reports) == 1 else None
        if image:
            image.pop('input')
        if image is None:
            verdict = 'source_rejected' if result.returncode == 1 and 'error' in (result.stderr if build else result.stdout) else 'failed'
        elif image['gaps']:
            verdict = 'gap'
        elif result.returncode:
            verdict = 'failed'
        elif kind == 'C host':
            host = work / 'host'
            result = subprocess.run(['cc', '-std=c11', '-I.', copy / 'host.c', './libboundary.a',
                                     '-pthread', '-lm', '-o', host], cwd=work, env=env,
                                    capture_output=True, text=True, timeout=60)
            if not result.returncode:
                launched = True
                result = subprocess.run([host], cwd=work, env=env, capture_output=True, text=True, timeout=60)
                verdict = 'pass' if (result.returncode, result.stdout, result.stderr) == (0, '', '') else 'failed'
            else:
                verdict = 'failed'
        elif artifact:
            if not image['built'] or image['nonempty_roots'] != [True]:
                return dict(action=kind, tier=tier, verdict='unavailable_root', image=image)
            launched = True
            result = subprocess.run([work / artifact], cwd=work, env=env, capture_output=True, text=True, timeout=120)
            verdict = 'pass' if (result.returncode, result.stdout, result.stderr) == (0, '', '') else 'failed'
        else:
            results = image['root_results'] or []
            if not results or not any(image['nonempty_roots']):
                verdict = 'unavailable_root'
            elif 'timed_out' in results:
                verdict = 'timed_out'
            else:
                verdict = 'pass' if all(r in ('pass', 'expected_panic') for r in results) else 'failed'
                snapshot = source / 'expected.txt'
                if snapshot.is_file():
                    want = snapshot.read_text().split('\n\n', 1)[0].rstrip() + '\n'
                    if result.stdout + f'exit: {result.returncode}\n' != want or result.stderr:
                        verdict = 'failed'
        return dict(action=kind, tier=tier, verdict=verdict, image=image, command=command,
                    status=result.returncode, launched=launched,
                    stdout=result.stdout.replace(str(work), '<work>'), stderr=result.stderr.replace(str(work), '<work>'))
    except subprocess.TimeoutExpired:
        return dict(action=kind, tier=tier, verdict='timed_out', image=image)


def capture(kova, directory, filters, jobs):
    with kova.open('rb') as binary:
        digest = hashlib.file_digest(binary, 'sha256').hexdigest()

    def run(spec):
        name, source, kind, tier = spec
        return dict(probe=name, source=source, compiler_sha256=digest,
                    **launch(kova, directory / tier, source, tier, kind))

    with ThreadPoolExecutor(max_workers=jobs) as pool:
        return list(pool.map(run, inventory(filters)))


def passed_roots(row):
    """A library host is one action; a merged runner has one action per root."""
    image = row['image']
    if not image or row['status'] != 0 or image['tier'] != row['tier']:
        return []
    roots, live = image['root_keys'], image['nonempty_roots']
    link = image['link']
    if (not roots or not all(roots) or len(set(roots)) != len(roots) or live != [True] * len(roots)
            or not image['built'] or image['gaps'] or image['unresolved'] or not image['closure_complete']
            or len(image['requested_roots']) != len(roots) or image['requested_roots'] != image['admitted_roots']):
        return []
    target = 'x86_64_linux_musl' if link == 'written' else 'x86_64_linux_gnu'
    if image['target'] != target:
        return []
    runtime = image['runtime']
    if row['action'] == 'system-linked tests':
        if link != 'system' or runtime != {'sanitized': 'address'}:
            return []
    elif row['action'] == 'C host':
        if link != 'library' or runtime != {'plain': {}}:
            return []
    elif runtime != {'checked_heap': {}}:
        return []
    if row['action'] in ('C host', 'written main'):
        if image['action'] != 'build' or not row['launched'] or row['stdout'] or row['stderr']:
            return []
        if row['action'] == 'C host':
            return ['C host']
        return roots if link in ('written', 'system') and len(roots) == 1 else []
    outcomes = image['root_results'] or []
    if (image['action'] != 'tests' or link not in ('hosted', 'written', 'system')
            or image['test_executions'] != live or len(outcomes) != len(roots) or not all(r in ('pass', 'expected_panic') for r in outcomes)):
        return []
    return roots


def summarize(rows, filters, root=ROOT):
    counts, actions, expected, seen, failures = Counter(), Counter(), set(inventory(filters, root)), set(), []
    keys = set()
    for row in rows:
        spec = tuple(row[k] for k in ('probe', 'source', 'action', 'tier'))
        if spec not in expected or spec in seen:
            failures.append(f'acceptance: unexpected or duplicate receipt: {spec}')
            continue
        seen.add(spec)
        _, source, kind, tier = spec
        verdict = row['verdict']
        if verdict == 'pass':
            roots = passed_roots(row)
            if not roots:
                failures.append(f'acceptance: pass without execution: {spec}')
                verdict = 'failed'
            else:
                image = row['image']
                actions[tier, image['link']] += len(roots)
                keys.update(encode((source, kind, tier, image['target'], image['link'], image['runtime'],
                                    image['root_keys'], root)) for root in roots)
        else:
            failures.append(f'acceptance: {verdict}: {spec}')
        counts[tier, verdict] += 1
    failures += [f'acceptance: missing receipt: {spec}' for spec in sorted(expected - seen)]
    return dict(probes={' / '.join(k): n for k, n in sorted(counts.items())},
                actions={' / '.join(k): n for k, n in sorted(actions.items())}), keys, failures


def validate(path, digest, root=ROOT):
    """Recheck the complete on-disk inventory even when the runner exited successfully."""
    try:
        rows = [json.loads(line) for line in path.read_text().splitlines()]
        for row in rows:
            if row['compiler_sha256'] != digest or row['command'] != arguments(row['action'], row['tier']):
                return [f"acceptance: wrong compiler or flags: {row['source']}"]
        return summarize(rows, None, root)[2]
    except (OSError, ValueError, TypeError, KeyError) as error:
        return [f'invalid acceptance receipt: {error}']


def main():
    import argparse

    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('--kova', required=True, type=Path)
    p.add_argument('--out', required=True, type=Path)
    p.add_argument('--filter')
    p.add_argument('--jobs', default=3, type=int)
    args = p.parse_args()
    args.out.mkdir(parents=True)
    rows = capture(args.kova.resolve(), args.out.resolve() / 'work', args.filter, args.jobs)
    (args.out / 'acceptance.jsonl').write_text(''.join(encode(row) + '\n' for row in rows))
    scores, _, failures = summarize(rows, args.filter)
    print(json.dumps(scores, indent=2))
    for failure in failures:
        print(failure)
    return bool(failures)


if __name__ == '__main__':
    sys.exit(main())
