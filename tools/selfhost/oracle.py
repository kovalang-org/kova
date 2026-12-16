#!/usr/bin/env python3
"""Compare two Kova installs on the same inputs, one boundary at a time."""

import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

from compare import Report, ROW_READERS, Skip, asan_report, has_fragments
import frontend

ROOT = Path(__file__).resolve().parents[2]
CASES = ROOT / 'tests/cases'
SIDECARS = ('std-prefix.image', 'std-hosted.pack', 'std-written.pack')
SMOKE = (
    b'fn main() {}\n',
    b'  fn  main() { }\n',
    b'fn main( {\n',
    b'fn main() { missing() }\n',
    b'import c\n\nfn main() { c::foo() }\n',
)
EPOCH = '946684800'
# These fixtures deliberately elicit framed ASan reports. Other stderr is exact.
ASAN_CASES = {
    ('dev_sanitized_heap_overflow', 'run'): (b'heap-buffer-overflow',),
    ('dev_sanitized_granule_edges', 'run'): (b'heap-buffer-overflow', b'heap-use-after-free'),
    ('export_handles', 'host'): (b'heap-use-after-free',),
}


def environment(root):
    # Preserve the caller's tool search and SDK inputs, fixed for the pair. Do not
    # inherit compiler controls, Git configuration, language or compiler flags.
    env = {k: os.environ[k] for k in ('PATH', 'SDKROOT', 'DEVELOPER_DIR', 'MACOSX_DEPLOYMENT_TARGET',
                                     'CPATH', 'C_INCLUDE_PATH', 'LIBRARY_PATH') if k in os.environ}
    env.update(PATH=env.get('PATH', os.defpath), CC=os.environ.get('CC', 'cc'), LC_ALL='C', TZ='UTC',
               SOURCE_DATE_EPOCH=EPOCH, GIT_AUTHOR_DATE=f'{EPOCH} +0000',
               GIT_COMMITTER_DATE=f'{EPOCH} +0000', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull)
    for key in ('HOME', 'TMPDIR', 'XDG_CACHE_HOME', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME',
                'XDG_STATE_HOME', 'XDG_RUNTIME_DIR'):
        path = root / key.lower()
        path.mkdir(mode=0o700)
        env[key] = str(path)
    return env


def require_local_links(root):
    # A copied link must not send either compiler back to mutable inputs in
    # the original tree, even if the target currently lies within that tree.
    if root.is_symlink():
        raise ValueError(f'input directory is a symlink: {root}')
    for path in root.rglob('*'):
        if path.is_symlink() and (path.readlink().is_absolute() or not path.resolve().is_relative_to(root)):
            raise ValueError(f'input symlink leaves the copied tree: {path}')


def pin_times(path):
    for entry in (*path.rglob('*'), path):
        os.utime(entry, (int(EPOCH), int(EPOCH)), follow_symlinks=False)


class Side:
    def __init__(self, exe, runtime, root):
        self.exe, self.runtime, self.root = exe, runtime, root
        self.env = environment(runtime)
        self.cwd = root / 'input'
        self.cwd.mkdir()

    def __call__(self, *args, stdin=b'', cwd=None, program=None, extra=None, timeout=300):
        return subprocess.run([program or self.exe, *args], cwd=cwd or self.cwd,
                              env=self.env | (extra or {}), input=stdin, capture_output=True, timeout=timeout)


def install(compiler, target, sidecars):
    target.mkdir()
    exe = target / 'kova'
    shutil.copy2(compiler, exe)
    support = target / 'kova-runtime'
    original = compiler.parent / support.name
    if original.is_dir():
        # The source receipt is install provenance, not compiler output. Keep it
        # installed (e.g. for `version`); do not include it in product comparisons.
        shutil.copytree(original, support, ignore=shutil.ignore_patterns(*(() if sidecars else SIDECARS)))
    if sidecars and not all((support / name).is_file() for name in SIDECARS):
        raise ValueError(f'{compiler}: installed std image and packs required')
    return exe


def pairs(compilers, root, observe):
    """Use fresh directories serially at identical absolute path spellings."""
    for i, exe in enumerate(compilers):
        active = root / 'active'
        active.mkdir()
        side = Side(exe, active, root)
        try:
            yield observe(side, i)
        finally:
            shutil.rmtree(side.cwd)
            # Keep per-side receipts (including artifact bytes), not per-side caches.
            receipts = active / 'receipts'
            if receipts.exists():
                receipts.rename(root / f'receipts-{i}')
            shutil.rmtree(active)


def front(compilers, root, sources, formatter):
    report = Report('front-end')
    for start in range(0, len(sources), 128):
        batch = sources[start:start + 128]
        left, right = pairs(compilers, root, lambda side, i: frontend.observe(
            side, side.cwd, [data for _, data in batch], formatter if i else None))
        expected = {(i, variant) for i in range(len(batch)) for variant in frontend.VARIANTS}
        if left.keys() - expected or right.keys() - expected:
            raise ValueError('front-end adapter returned an unexpected input')
        for i, variant in sorted(expected):
            report.compare(f'{batch[i][0]} ({variant})', left.get((i, variant)), right.get((i, variant)))
    return report.finish()


def hash_env(path):
    return {'KOVA_INTERNAL_RESULT_HASHES': str(path), 'KOVA_INTERNAL_RESULT_HASHES_ALL': '1',
            'KOVA_INTERNAL_STD_PACK_DIFF': '1'}


def check_installed(sidecars, compilers, root):
    def probe(side, _):
        path = side.runtime / 'std.tsv'
        source = side.cwd / 'main.kova'
        source.write_bytes((ROOT / 'bench/startup/hello/kova/src/main.kova').read_bytes())
        pin_times(side.cwd)
        # A file on disk is not proof it was accepted. Probe the declaration
        # origin separately, then require a linked fragment of each pack form.
        checked = side('check', '--no-cache', 'main.kova',
                       extra=hash_env(path) | {'KOVA_INTERNAL_STD_PREFIX_DIFF': '1'})
        origin = b'std-image' if sidecars else b'std-memory'
        if checked.returncode or not path.exists() or origin not in path.read_bytes().splitlines():
            raise ValueError(f'{side.exe}: did not observe {origin!r}: {checked.stdout!r} {checked.stderr!r}')
        for form, action in (('written', ['build', '--out-dir=out']), ('hosted', ['run'])):
            result = side(*action, '--no-cache', 'main.kova',
                          extra={'KOVA_INTERNAL_STD_PACK_STATS': '1'})
            if result.returncode or (sidecars != any(line.startswith(f'std pack: {form} linked='.encode())
                    and not line.split(b' linked=')[1].startswith(b'0/') for line in result.stderr.splitlines())):
                raise ValueError(f'{side.exe}: unexpected {form} pack use: {result.stdout!r} {result.stderr!r}')
        return True

    left, right = pairs(compilers, root, probe)
    return left and right


def inventory(root):
    for path in sorted(root.rglob('*')):
        name = path.relative_to(root).as_posix()
        if path.is_symlink():
            yield name, os.fsencode(os.readlink(path))
        elif path.is_file():
            yield name, path
        elif path.is_dir():
            yield name, 'directory'
        else:
            raise ValueError(f'unexpected output type: {path}')


def emission_rows(path, action):
    return {f'{action} {key}': value for key, value in ROW_READERS['emission'](path.read_bytes()).items()}


def read_trace(path, status, boundary):
    if not (path / 'complete').is_file():
        return None
    rows = {'snapshot verdict': status}
    actions = sorted((p for p in path.iterdir() if p.is_dir()), key=lambda p: int(p.name))
    if not actions or [a.name for a in actions] != [str(i) for i in range(len(actions))]:
        return None
    for action in actions:
        if not all((action / f).is_file() for f in ('argv', 'exit', 'stdout', 'stderr')):
            return None
        argv = json.loads((action / 'argv').read_bytes())
        compiler = argv[0] == '<kova>'
        command = argv[1] if compiler else Path(argv[0]).name
        name = f'{action.name}: {command}'
        rows[name + ' argv'] = json.dumps(argv).encode()
        rows[name + ' exit'] = (action / 'exit').read_bytes()
        if boundary == 'emission':
            if compiler and argv[1] in ('build', 'run', 'test'):
                hashes = action / 'hashes'
                if not hashes.is_file():
                    print(f'INCOMPLETE {path.name}: {name}: missing fragment dump (exit {rows[name + " exit"]!r})')
                    return None
                rows.update(emission_rows(hashes, name))
            if status == 'fail':
                # Even a known instrumentation-only snapshot failure must agree
                # across the two compilers; do not exempt its diagnostic bytes.
                rows[name + ' stdout'] = (action / 'stdout').read_bytes()
                rows[name + ' stderr'] = (action / 'stderr').read_bytes()
            continue
        rows[name + ' stdout'] = (action / 'stdout').read_bytes()
        stderr = (action / 'stderr').read_bytes()
        if sys.platform == 'linux' and (faults := ASAN_CASES.get((path.name, command))):
            stderr = asan_report(stderr, faults)
        rows[name + ' stderr'] = stderr
        for key, value in inventory(action / 'files'):
            rows[f'{name} output {key}'] = value
    return rows


def case_observer(runner, case_paths, jobs, boundary):
    def observe(side, _):
        for path in case_paths:
            shutil.copytree(path, side.cwd / path.parent.name / path.name, symlinks=True)
        pin_times(side.cwd)
        receipts = side.runtime / 'receipts'
        receipts.mkdir()
        report = receipts / 'cases.jsonl'
        extra = {'KOVA_CASE_TRACE': str(receipts)}
        if boundary == 'emission':
            extra['KOVA_CASE_TRACE_EMISSION'] = '1'
        result = side(side.exe, side.cwd, f'--jobs={jobs}', f'--report={report}', program=runner,
                      extra=extra, timeout=3600)
        if result.returncode not in (0, 1, 125) or not report.is_file():
            raise ValueError(f'case runner exit {result.returncode}: {result.stdout[-2000:]!r} {result.stderr[-2000:]!r}')
        rows = [json.loads(line) for line in report.read_bytes().splitlines()]
        statuses = {row['case']: row['status'] for row in rows}
        if len(rows) != len(statuses):
            raise ValueError('duplicate case receipt')
        output = result.stdout.decode(errors='replace')
        skips = {}
        for line in output.splitlines():
            if line.startswith('skip ') and ': ' in line:
                name, why = line[5:].split(': ', 1)
                if statuses.get(name) == 'not-run':
                    skips[name] = why
        failures = sorted(name for name, status in statuses.items() if status not in ('pass', 'not-run'))
        if failures:
            print(f'{side.exe}: {len(failures)} case snapshot failures: {", ".join(failures)}', flush=True)
            print(output)
        return statuses, skips
    return observe


def cases(compilers, root, runner, case_paths, jobs, boundary):
    root.mkdir()
    start = int(time.time())
    observations = list(pairs(compilers, root, case_observer(runner, case_paths, jobs, boundary)))
    report = Report(f'case {boundary}', (start, int(time.time())))
    expected = {p.name: p for p in case_paths}
    # Result hashing reparses source and can change diagnostic wording, positions
    # and fixes on these refusals. The uninstrumented command pass checks them.
    hash_diagnostic_cases = {'err_map_brackets', 'err_type_alias_diagnostics', 'err_type_too_big_c'}
    ok = True
    actions, dumps, with_fragments = ([0, 0] for _ in range(3))
    for name in sorted(expected.keys() | observations[0][0].keys() | observations[1][0].keys()):
        rows = []
        for i, (statuses, skips) in enumerate(observations):
            path = root / f'receipts-{i}' / name
            status = statuses.get(name)
            if name not in expected or status is None:
                rows.append(None)
            elif status == 'not-run' and not path.exists() and name in skips:
                rows.append(Skip(skips[name]))
                # Only a fixture explicitly assigned to another target may skip.
                ok &= skips[name].startswith('the build is for `')
            else:
                receipt = read_trace(path, status, boundary)
                rows.append(receipt)
                if receipt is not None:
                    actions[i] += sum(k.endswith(' argv') for k in receipt)
                    dumps[i] += sum(k.endswith(' frag') for k in receipt)
                    with_fragments[i] += sum(bool(v or receipt[k + '-order'])
                                             for k, v in receipt.items() if k.endswith(' frag'))
                ok &= (status == 'pass' or (boundary == 'emission' and status == 'fail'
                       and name in hash_diagnostic_cases and receipt is not None
                       and not has_fragments(receipt)))
        (report.emission if boundary == 'emission' else report.compare)(name, *rows)
    finished = report.finish()
    print(f'case {boundary} actions (left/right): {actions[0]}/{actions[1]}')
    if boundary == 'emission':
        print(f'case emission dumps (left/right): {dumps[0]}/{dumps[1]}, '
              f'with fragments: {with_fragments[0]}/{with_fragments[1]}')
    shutil.rmtree(root)
    return ok and finished


def packages(compilers, root, paths, boundary):
    root.mkdir()
    report = Report(f'package {boundary}')
    ok = True
    for path in paths:
        for tier in ('dev', 'release'):
            for sub in (('build', 'test') if boundary == 'emission' else ('check', 'build', 'test')):
                def observe(side, _):
                    target = side.cwd / 'package'
                    shutil.copytree(path, target, symlinks=True)
                    pin_times(target)
                    receipt = side.runtime / 'receipts'
                    receipt.mkdir()
                    dump = receipt / 'hashes'
                    flags = ['--release'] if tier == 'release' else []
                    if sub == 'build':
                        flags.append('--out-dir=out')
                    if boundary == 'emission':
                        ran = side(sub, *flags, '--no-cache', '.', cwd=target,
                                   extra=hash_env(dump) | {'KOVA_INTERNAL_RESULT_HASHES_ONLY': '1'})
                        return ({'exit': ran.returncode, 'stderr': ran.stderr, 'stdout': ran.stdout,
                                 **emission_rows(dump, 'package')} if dump.is_file() else None)
                    ran = side(sub, *flags, '--no-cache', '.', cwd=target)
                    out = target / 'out'
                    if out.exists():
                        out.rename(receipt / 'out')
                    sources = {f'source {p.relative_to(target)}': p.read_bytes()
                               for p in sorted(target.rglob('*.kova'))}
                    return {'exit': ran.returncode, 'stdout': ran.stdout, 'stderr': ran.stderr, **sources}
                start = int(time.time())
                left, right = pairs(compilers, root, observe)
                report.archive_window = (start, int(time.time()))
                name = f'{path.relative_to(ROOT)} ({tier} {sub})' if path.is_relative_to(ROOT) else f'{path} ({tier} {sub})'
                for rows in (left, right):
                    if rows is not None and rows['exit'] != 0:
                        print(f'FAIL package {boundary}: {name}: exit {rows["exit"]}: '
                              f'{rows.get("stdout", b"")!r} {rows.get("stderr", b"")!r}')
                        ok = False
                if boundary == 'command':
                    for i, rows in enumerate((left, right)):
                        outputs = dict(inventory(root / f'receipts-{i}/out'))
                        if sub == 'build' and rows['exit'] == 0 and not any(isinstance(v, Path) for v in outputs.values()):
                            print(f'FAIL package command: {name}: successful build wrote no files')
                            ok = False
                        rows.update({f'output {key}': value for key, value in outputs.items()})
                    report.compare(name, left, right)
                else:
                    report.emission(name, left, right)
                    if sub == 'build' and any(rows is not None and not has_fragments(rows) for rows in (left, right)):
                        print(f'FAIL package emission: {name}: successful build must emit fragments')
                        ok = False
                for i in range(2):
                    shutil.rmtree(root / f'receipts-{i}')
    return report.finish() and ok


def scoreboard():
    sys.path[:0] = [str(ROOT / 'bench'), str(ROOT / 'tools')]
    from scoreboard_inputs import packages as inventory_packages
    return [path for path, _, _ in inventory_packages()]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('left', type=Path)
    parser.add_argument('right', type=Path)
    parser.add_argument('--smoke', action='store_true', help='compare only the fixed front-end sample')
    parser.add_argument('--formatter', type=Path, help='standalone formatter instead of the right check adapter')
    parser.add_argument('--boundary', choices=('front-end', 'command', 'emission', 'all'), default='all')
    parser.add_argument('--sidecars', choices=('absent', 'installed', 'both'), default='both')
    parser.add_argument('--runner', type=Path, default=ROOT / 'zig-out/bin/cases')
    parser.add_argument('--filter', default='', help='substring of a case path')
    parser.add_argument('--scoreboard', action='store_true', help='also compare the scoreboard packages')
    parser.add_argument('--packages-only', action='store_true', help='omit the case corpus')
    parser.add_argument('--package', action='append', type=Path, default=[])
    parser.add_argument('--jobs', type=int, choices=(1, 2, 3), default=1)
    parser.add_argument('--scratch', type=Path, help='parent for the disposable comparison directory')
    args = parser.parse_args()
    compilers = [args.left.resolve(strict=True), args.right.resolve(strict=True)]
    formatter = args.formatter.resolve(strict=True) if args.formatter else None
    if formatter and not (args.smoke or args.boundary == 'front-end'):
        parser.error('--formatter requires --boundary front-end or --smoke')
    case_paths = [] if args.packages_only or args.smoke else sorted(
        p for p in CASES.glob('*/*') if p.is_dir() and args.filter in str(p.relative_to(CASES)))
    paths = list(dict.fromkeys([*(scoreboard() if args.scoreboard else ()), *(p.resolve() for p in args.package)]))
    if args.packages_only and (not paths or args.filter or args.smoke):
        parser.error('--packages-only requires packages and excludes --filter and --smoke')
    if not case_paths and not args.packages_only and not args.smoke:
        parser.error('filter matches no cases')
    if any(not p.is_dir() for p in paths):
        parser.error('package directory does not exist')
    if missing := next((p for p in case_paths if not (p / 'expected.txt').is_file()), None):
        parser.error(f'{missing}: missing expected.txt')
    if len({p.name for p in case_paths}) != len(case_paths):
        parser.error('duplicate case names')
    for path in (*case_paths, *paths):
        require_local_links(path)
    ok = True
    with tempfile.TemporaryDirectory(prefix='kova-oracle-', dir=args.scratch) as work:
        root = Path(work).resolve()
        if args.smoke:
            # The adapter stops before std. No runtime or install copy is needed here.
            return int(not front(compilers, root, [(str(i + 1), data) for i, data in enumerate(SMOKE)], formatter))
        runner = root / 'cases'
        if case_paths and args.boundary != 'front-end':
            # Workers re-exec the runner. Pin that file too, so a concurrent
            # install cannot make the two sides use different fixture actions.
            shutil.copy2(args.runner.resolve(strict=True), runner)
        lanes = {'absent': [False], 'installed': [True], 'both': [False, True]}[args.sidecars]
        for sidecars in lanes:
            lane = root / ('installed' if sidecars else 'absent')
            lane.mkdir()
            copies = [install(p, lane / tag, sidecars) for p, tag in zip(compilers, ('left', 'right'))]
            print(f'== std sidecars: {lane.name} ==', flush=True)
            if args.boundary in ('front-end', 'all'):
                sources = [(str(p.relative_to(ROOT) if p.is_relative_to(ROOT) else p), p.read_bytes())
                           for tree in [*case_paths, *paths] for p in sorted(tree.rglob('*.kova'))]
                ok &= front(copies, lane, sources, formatter)
            if args.boundary != 'front-end':
                check_installed(sidecars, copies, lane)
                for boundary in ('command', 'emission') if args.boundary == 'all' else (args.boundary,):
                    if case_paths:
                        ok &= cases(copies, lane / f'case-{boundary}', runner, case_paths, args.jobs, boundary)
                    if paths:
                        ok &= packages(copies, lane / f'package-{boundary}', paths, boundary)
    return 0 if ok else 1


if __name__ == '__main__':
    try:
        sys.exit(main())
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f'oracle: {error}')
