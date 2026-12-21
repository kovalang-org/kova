#!/usr/bin/env python3
"""Compare two Kova installs on the same inputs, one boundary at a time."""

import argparse
import json
import os
import pwd
import re
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import time

import baseline
from compare import Report, ROW_READERS, Skip, asan_report, has_fragments
import frontend
from formatter_smoke import SMOKE

ROOT = Path(__file__).resolve().parents[2]
CASES = ROOT / 'tests/cases'
STORE = Path('/var/tmp') / f'kova-oracle-{os.geteuid()}'
PLACEMENT_ENV = 'KOVA_INTERNAL_IMAGE_PLACEMENT'
PLACEMENT_FILE = re.compile(r'(?:program|test-server|test-[0-9a-f]{32})\.tsv')
STD_PROBE = Path('bench/startup/hello/kova/src/main.kova')
COLD = {'serde_json': 'tests/cases/encoding/serde_json', 'anonymous': 'tests/cases/generics/anonymous',
        'frontend': 'bench/frontend/kova', 'lox': 'bench/lox/kova'}
SIDECARS = ('std-prefix.image', 'std-hosted.pack', 'std-written.pack')
EPOCH = '946684800'
# The capture worker inherits the store lease and passes it to its commands.
CAPTURE_FDS = ()
# These fixtures deliberately elicit framed ASan reports. Other stderr is exact.
ASAN_CASES = {
    ('dev_sanitized_heap_overflow', 'run'): (b'heap-buffer-overflow',),
    ('dev_sanitized_granule_edges', 'run'): (b'heap-buffer-overflow', b'heap-use-after-free'),
    ('export_handles', 'host'): (b'heap-use-after-free',),
}


def controls():
    # Preserve the caller's tool search and SDK inputs, fixed for the pair. Do not
    # inherit compiler controls, Git configuration, language or compiler flags.
    env = {k: os.environ[k] for k in ('PATH', 'SDKROOT', 'DEVELOPER_DIR', 'MACOSX_DEPLOYMENT_TARGET',
                                     'CPATH', 'C_INCLUDE_PATH', 'LIBRARY_PATH') if k in os.environ}
    env.update(PATH=env.get('PATH', os.defpath), CC=os.environ.get('CC', 'cc'), LC_ALL='C', TZ='UTC',
               SOURCE_DATE_EPOCH=EPOCH, GIT_AUTHOR_DATE=f'{EPOCH} +0000',
               GIT_COMMITTER_DATE=f'{EPOCH} +0000', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull,
               GIT_ATTR_NOSYSTEM='1', GIT_NO_REPLACE_OBJECTS='1')
    return env


def environment(root):
    env = controls()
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
                              env=self.env | (extra or {}), input=stdin, capture_output=True, timeout=timeout,
                              pass_fds=CAPTURE_FDS)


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


def collect(exe, root, observe, receipt, i=0):
    """Use fresh directories at identical absolute path spellings."""
    active = root / 'active'
    active.mkdir()
    side = Side(exe, active, root)
    try:
        result = observe(side, i)
        if (active / 'receipts').exists():
            (active / 'receipts').rename(receipt)
        return result
    finally:
        shutil.rmtree(side.cwd)
        shutil.rmtree(active)


def pairs(compilers, root, observe):
    for i, exe in enumerate(compilers):
        yield collect(exe, root, observe, root / f'receipts-{i}', i)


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


def check_installed(sidecars, compilers, root, source_root=ROOT):
    def probe(side, _):
        path = side.runtime / 'std.tsv'
        source = side.cwd / 'main.kova'
        source.write_bytes((source_root / STD_PROBE).read_bytes())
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

    return all(pairs(compilers, root, probe))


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


def placement_rows(path, action):
    rows = {}
    for image in sorted(path.iterdir()):
        data = image.read_bytes()
        if (not PLACEMENT_FILE.fullmatch(image.name) or not data.startswith(b'placement\t1\nentry\t')
                or not data.endswith(b'\ncomplete\n')):
            raise ValueError(f'invalid placement receipt: {image}')
        rows[f'{action} placement {image.stem}'] = data
    return rows


def placement_probe(side, root):
    # An empty placement directory is valid for a written route, refusal, or
    # warm pass hit. Demand both hosted test routes on a known cold input so
    # missing recorder support cannot look like parity.
    root.mkdir(exist_ok=True)
    source = side.cwd / 'placement.test.kova'
    source.write_text('test "first" {}\n\ntest "second" {}\n')
    os.utime(source, (int(EPOCH), int(EPOCH)))
    for route, flags in (('test-server', []), ('test-helper', ['--internal-test-timeout=30'])):
        path = root / route
        path.mkdir()
        ran = side('test', *flags, '--no-cache', source.name, extra={PLACEMENT_ENV: str(path)})
        names = {p.name for p in path.iterdir()}
        expected = names == {'test-server.tsv'} if route == 'test-server' else (
            len(names) == 2 and all(n.startswith('test-') and n != 'test-server.tsv' for n in names))
        if ran.returncode or not expected:
            raise ValueError(f'{side.exe}: {route} placement not recorded: {sorted(names)} '
                             f'(exit {ran.returncode}: {ran.stdout!r} {ran.stderr!r})')
    source.unlink()


def placement_probes(report, artifacts):
    for route in ('test-server', 'test-helper'):
        report.compare(route, *(placement_rows(p / route, route) for p in artifacts))


def trace_actions(path):
    if not (path / 'complete').is_file():
        return None
    actions = sorted((p for p in path.iterdir() if p.is_dir()), key=lambda p: int(p.name))
    return actions if actions and [a.name for a in actions] == [str(i) for i in range(len(actions))] else None


def action_stderr(case, command, stderr):
    if sys.platform == 'linux' and (faults := ASAN_CASES.get((case, command))):
        return asan_report(stderr, faults)
    return stderr


def read_trace(path, status, boundary):
    if (actions := trace_actions(path)) is None:
        return None
    rows = {'snapshot verdict': status}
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
        rows[name + ' stderr'] = action_stderr(path.name, command, (action / 'stderr').read_bytes())
        if boundary == 'placement':
            if compiler and command in ('run', 'test'):
                if not (action / 'placement').is_dir():
                    return None
                rows.update(placement_rows(action / 'placement', name))
            continue
        for key, value in inventory(action / 'files'):
            rows[f'{name} output {key}'] = value
    return rows


def stage_cases(side, case_paths):
    cases = [shutil.copytree(path, side.cwd / path.parent.name / path.name, symlinks=True)
             for path in case_paths]
    pin_times(side.cwd)
    receipts = side.runtime / 'receipts'
    receipts.mkdir()
    return cases, receipts


def check_observer(case_paths, jobs, *, reference=None, inventory=False, candidate_inputs=None):
    """Opt-in Linux check capture for collect(), using the compiler directly, not record_case.sh."""
    sys.path.insert(0, str(ROOT / 'tools/gate'))
    try:
        import case_watch
        import check_trace
    finally:
        sys.path.pop(0)
    if inventory != (reference is None):
        raise ValueError('choose reference-guided parity or standalone inventory')
    if jobs < 1 or len({p.name for p in case_paths}) != len(case_paths):
        raise ValueError('need positive jobs and unique case names')

    def observe(side, _):
        for path in case_paths:
            require_local_links(path)
        cases, receipts = stage_cases(side, sorted(case_paths, key=lambda p: p.name))
        slots = {case: i for i, case in enumerate(cases)}
        env = side.env | (candidate_inputs or {})

        def run(case, watchdog):
            work = side.runtime / 'tmpdir/cases' / f'cases-{slots[case]}' / 'tmp'
            (watchdog / 'active').symlink_to(work / 'active')
            return check_trace.worker(case, work, side.exe, env, receipts, reference, inventory, deadline)

        start = int(time.time())
        deadline = time.monotonic() + 3600
        statuses, skips = {}, {}
        for case, result in case_watch.guarded(jobs, cases, run):
            if result is None:
                statuses[case.name] = 'fail'
            elif reason := result[0]:
                statuses[case.name] = 'not-run'
                skips[case.name] = reason
            else:
                statuses[case.name] = 'pass'
        failed = [c.name for c in cases if statuses.get(c.name) not in ('pass', 'not-run')]
        if failed:
            raise ValueError(f'incomplete check capture: {failed}')
        (receipts / 'summary.json').write_text(json.dumps([statuses, skips, [start, int(time.time())]]))
    return observe


def case_observer(runner, case_paths, jobs, boundary, extra=None):
    def observe(side, _):
        _, receipts = stage_cases(side, case_paths)
        report = receipts / 'cases.jsonl'
        flags = {'KOVA_CASE_TRACE': str(receipts), **(extra or {})}
        if boundary == 'emission':
            flags['KOVA_CASE_TRACE_EMISSION'] = '1'
        if boundary == 'placement':
            placement_probe(side, receipts)
            flags['KOVA_CASE_TRACE_PLACEMENT'] = '1'
        start = int(time.time())
        result = side(side.exe, side.cwd, f'--jobs={jobs}', f'--report={report}', program=runner,
                      extra=flags, timeout=3600)
        end = int(time.time())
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
            print(f'{side.exe}: {len(failures)} case runner failures: {", ".join(failures)}', flush=True)
            print(output)
        (receipts / 'summary.json').write_text(json.dumps([statuses, skips, [start, end]]))
    return observe


def load_cases(artifact, expected, boundary):
    statuses, skips, window = json.loads((artifact / 'summary.json').read_text())
    # Result hashing reparses source and can change diagnostic wording, positions
    # and fixes on these refusals. The uninstrumented command pass checks them.
    hash_diagnostic_cases = {'err_map_brackets', 'err_type_alias_diagnostics', 'err_type_too_big_c'}
    rows = {}
    ok = statuses.keys() == expected
    actions = dumps = with_fragments = images = 0
    for name in sorted(expected | statuses.keys()):
        path = artifact / name
        status = statuses.get(name)
        receipt = None
        if status is not None and name in expected:
            if status == 'not-run' and not path.exists() and name in skips:
                receipt = Skip(skips[name])
                # Only a fixture explicitly assigned to another target may skip.
                ok &= receipt.reason.startswith('the build is for `')
            else:
                receipt = read_trace(path, status, boundary)
                if receipt is not None:
                    actions += sum(k.endswith(' argv') for k in receipt)
                    images += sum(' placement ' in k for k in receipt)
                    dumps += sum(k.endswith(' frag') for k in receipt)
                    with_fragments += sum(bool(v or receipt[k + '-order'])
                                          for k, v in receipt.items() if k.endswith(' frag'))
                ok &= receipt is not None and (status == 'pass' or (
                    boundary == 'emission' and status == 'fail' and name in hash_diagnostic_cases
                    and not has_fragments(receipt)))
        rows[name] = receipt
    return rows, window, (actions, dumps, with_fragments, images), ok and actions > 0


def compare_cases(artifacts, case_paths, boundary):
    expected = {p.name for p in case_paths}
    (left, lw, lc, lok), (right, rw, rc, rok) = [load_cases(p, expected, boundary) for p in artifacts]
    report = Report(f'case {boundary}', (lw, rw))
    compare = report.emission if boundary == 'emission' else report.compare
    if boundary == 'placement':
        placement_probes(report, artifacts)
    for name in sorted(left.keys() | right.keys()):
        compare(name, left.get(name), right.get(name))
    print(f'case {boundary} actions (left/right): {lc[0]}/{rc[0]}')
    if boundary == 'emission':
        print(f'case emission dumps (left/right): {lc[1]}/{rc[1]}, with fragments: {lc[2]}/{rc[2]}')
    if boundary == 'placement':
        print(f'case hosted images (left/right, excluding probes): {lc[3]}/{rc[3]}')
    return report.finish() and lok and rok


def cases(compilers, root, runner, case_paths, jobs, boundary):
    root.mkdir()
    list(pairs(compilers, root, case_observer(runner, case_paths, jobs, boundary)))
    ok = compare_cases([root / f'receipts-{i}' for i in range(2)], case_paths, boundary)
    shutil.rmtree(root)
    return ok


def package_actions(paths, boundary, source_root):
    for path in paths:
        name = str(path.relative_to(source_root)) if path.is_relative_to(source_root) else str(path)
        for tier in ('dev', 'release'):
            for sub in {'emission': ('build', 'test'), 'placement': ('test',)}.get(
                    boundary, ('check', 'build', 'test')):
                yield f'{name} ({tier} {sub})', path, tier, sub


def package_observer(path, tier, sub, boundary):
    def observe(side, _):
        target = side.cwd / 'package'
        shutil.copytree(path, target, symlinks=True)
        pin_times(target)
        receipt = side.runtime / 'receipts'
        receipt.mkdir()
        flags = ['--release'] if tier == 'release' else []
        if sub == 'build':
            flags.append('--out-dir=out')
        extra = (hash_env(receipt / 'hashes') | {'KOVA_INTERNAL_RESULT_HASHES_ONLY': '1'}
                 if boundary == 'emission' else {})
        if boundary == 'placement':
            (receipt / 'placement').mkdir()
            extra = {PLACEMENT_ENV: str(receipt / 'placement')}
        start = int(time.time())
        ran = side(sub, *flags, '--no-cache', '.', cwd=target, extra=extra)
        (receipt / 'summary.json').write_text(json.dumps([ran.returncode, [start, int(time.time())]]))
        (receipt / 'stdout').write_bytes(ran.stdout)
        (receipt / 'stderr').write_bytes(ran.stderr)
        if boundary == 'command':
            (receipt / 'source').mkdir()
            if (target / 'out').exists():
                (target / 'out').rename(receipt / 'out')
            for p in sorted(target.rglob('*.kova')):
                source = receipt / 'source' / p.relative_to(target)
                source.parent.mkdir(parents=True, exist_ok=True)
                shutil.copyfile(p, source)
    return observe


def load_package(receipt, boundary, sub, name):
    status, window = json.loads((receipt / 'summary.json').read_text())
    rows = {'exit': status, 'stdout': (receipt / 'stdout').read_bytes(), 'stderr': (receipt / 'stderr').read_bytes()}
    if status:
        print(f'FAIL package {boundary}: {name}: exit {status}: {rows["stdout"]!r} {rows["stderr"]!r}')
    ok = status == 0
    if boundary == 'emission':
        if not (receipt / 'hashes').is_file():
            return None, window, False
        rows.update(emission_rows(receipt / 'hashes', 'package'))
        ok &= sub != 'build' or has_fragments(rows)
    elif boundary == 'placement':
        rows.update(placement_rows(receipt / 'placement', 'package'))
    else:
        sources = receipt / 'source'
        rows.update({f'source {p.relative_to(sources)}': p.read_bytes() for p in sorted(sources.rglob('*.kova'))})
        outputs = dict(inventory(receipt / 'out'))
        rows.update({f'output {key}': value for key, value in outputs.items()})
        ok &= sub != 'build' or any(isinstance(v, Path) for v in outputs.values())
    if not ok and not status:
        print(f'FAIL package {boundary}: {name}: successful build recorded no output')
    return rows, window, ok


def compare_package(report, artifacts, name, sub, boundary):
    (left, lw, lok), (right, rw, rok) = [load_package(p, boundary, sub, name) for p in artifacts]
    report.archive_windows = (lw, rw)
    (report.emission if boundary == 'emission' else report.compare)(name, left, right)
    return lok and rok


def packages(compilers, root, paths, boundary):
    root.mkdir()
    report = Report(f'package {boundary}')
    ok = True
    for name, path, tier, sub in package_actions(paths, boundary, ROOT):
        list(pairs(compilers, root, package_observer(path, tier, sub, boundary)))
        artifacts = [root / f'receipts-{i}' for i in range(2)]
        ok &= compare_package(report, artifacts, name, sub, boundary)
        for artifact in artifacts:
            shutil.rmtree(artifact)
    return report.finish() and ok


def scoreboard():
    sys.path[:0] = [str(ROOT / 'bench'), str(ROOT / 'tools')]
    from scoreboard_inputs import packages as inventory_packages
    return [path for path, _, _ in inventory_packages()]


def capture_suite(exe, runner, fixtures, score, root, output, sidecars, boundary, validate):
    case_paths = sorted(p for p in (fixtures / 'tests/cases').glob('*/*') if p.is_dir())
    for path in (*case_paths, *score):
        require_local_links(path)
    check_installed(sidecars, [exe], root, fixtures)
    collect(exe, root, case_observer(runner, case_paths, 1, boundary), output / 'cases')
    if validate and not load_cases(output / 'cases', {p.name for p in case_paths}, boundary)[3]:
        raise ValueError('main case capture did not complete with passing snapshots and eligible skips')
    for i, (name, path, tier, sub) in enumerate(package_actions(score, boundary, fixtures)):
        receipt = output / str(i)
        collect(exe, root, package_observer(path, tier, sub, boundary), receipt)
        if validate and not load_package(receipt, boundary, sub, name)[2]:
            raise ValueError(f'incomplete main package capture: {name}')


def compare_suite(fixtures, score, left, right, boundary):
    cases = [p for p in (fixtures / 'tests/cases').glob('*/*') if p.is_dir()]
    ok = compare_cases([p / 'cases' for p in (left, right)], cases, boundary)
    report = Report(f'package {boundary}')
    for i, (name, _, _, sub) in enumerate(package_actions(score, boundary, fixtures)):
        ok &= compare_package(report, [p / str(i) for p in (left, right)], name, sub, boundary)
    return report.finish() and ok


def cold_counts(exe, fixtures, root, output, sidecars):
    from build_scale.gen import write_package

    check_installed(sidecars, [exe], root, fixtures)
    generated = root / 'generated'
    write_package(generated, 100_000, 964)
    counts = {}
    for name, path in ({k: fixtures / p for k, p in COLD.items()} | {'100k': generated}).items():
        counts[name] = {}
        for tier in ('dev', 'release'):
            for action in ('check', 'build'):
                def observe(side, _):
                    target = side.cwd / 'package'
                    shutil.copytree(path, target, symlinks=True)
                    pin_times(target)
                    stats = side.runtime / 'perf.csv'
                    flags = ['--release'] if tier == 'release' else []
                    result = side('stat', '-x;', '--no-big-num', '-e', 'instructions:u', '-o', stats, '--',
                                  side.exe, action, *flags, '--no-cache', '.', cwd=target, program='perf')
                    if result.returncode:
                        raise ValueError(f'cold {name} {tier} {action}: {result.stdout!r} {result.stderr!r}')
                    rows = [line.split(';') for line in stats.read_text().splitlines() if ';' in line]
                    if (len(rows) != 1 or rows[0][2] != 'instructions:u' or not rows[0][0].isdigit()
                            or int(rows[0][0]) <= 0 or float(rows[0][4]) != 100):
                        raise ValueError(f'no complete instructions:u count for {name} {tier} {action}: {rows}')
                    return int(rows[0][0])

                counts[name][f'{tier} {action}'] = collect(exe, root, observe, None)
    (output / 'instructions.json').write_text(json.dumps(counts, indent=2) + '\n')


def baseline_worker(request):
    # Retain the workspace lease even if the process waiting on us is killed.
    global CAPTURE_FDS
    lease, source, runner, fixtures, score, root, output, sidecars, boundary, validate = json.loads(request.read_text())
    if not os.path.samestat(os.fstat(lease), (request.parent.parent / '.lock').stat()):
        raise ValueError('capture worker did not inherit the store lease')
    CAPTURE_FDS = (lease,)
    root = Path(root)
    root.mkdir()
    try:
        exe = install(Path(source), root / 'bin', sidecars)
        if boundary == 'measure':
            sys.path[:0] = [str(ROOT / 'bench')]
            cold_counts(exe, Path(fixtures), root, Path(output), sidecars)
        else:
            capture_suite(exe, Path(runner), Path(fixtures), list(map(Path, score)), root, Path(output),
                          sidecars, boundary, validate)
    finally:
        shutil.rmtree(root)


def queue(kind, shared):
    if shared:
        return [ROOT / 'tools/heavy.sh', kind, '--']
    if kind == 'cases' and sys.platform == 'linux':
        return ['systemd-run', '--user', '--scope', '--quiet', '--expand-environment=no', '-p', 'Delegate=yes', '--']
    return []


def queued(kind, shared, env, *command):
    # Admission uses the host session; the command starts with only pinned inputs.
    return [*queue(kind, shared), '/usr/bin/env', '-i', *(f'{k}={v}' for k, v in env.items()), *command]


def baseline_build(sha, mode, recorder, work, staging, score, lease, shared, zig_cache):
    tree = work / 'checkout'
    home = work / 'build-env'
    home.mkdir()
    env = environment(home) | {'ZIG_GLOBAL_CACHE_DIR': zig_cache}
    subprocess.run(['git', 'clone', '--quiet', '--shared', '--no-checkout', '--template=', ROOT, tree],
                   check=True, env=env, pass_fds=(lease,))
    subprocess.run(['git', '-C', tree, '-c', 'core.autocrlf=false', 'checkout', '--quiet', '--detach', sha],
                   check=True, env=env, pass_fds=(lease,))
    # Older revisions need to request the installed std artifacts explicitly.
    script = (tree / 'build.zig').read_text()
    options = [f'-D{name}=true' for name in ('std-pack', 'std-prefix-image') if f'b.option(bool, "{name}",' in script]
    if recorder:
        options.append(f'-D{recorder}=true')
    helper = tree / 'tools/zig_reference.py'
    build = [sys.executable, '-B', helper] if helper.exists() else ['zig', 'build']
    result = subprocess.run(queued('test' if mode == 'Debug' else 'build', shared, env,
                                   *build, '-j3', 'install', 'cases-runner',
                                   f'-Doptimize={mode}', *options, '--prefix', staging / 'install'),
                            cwd=tree, pass_fds=(lease,))
    if result.returncode:
        raise ValueError(f'main {mode} build failed (exit {result.returncode})')
    if not all((staging / 'install/bin' / name).is_file() for name in ('kova', 'cases')):
        raise ValueError('main build did not install kova and the case runner')
    fixtures = staging / 'fixtures'
    for name in ['tests/cases', *score]:
        shutil.copytree(tree / name, fixtures / name, symlinks=True)
    # The probe lies inside one of the scoreboard packages.
    if not (fixtures / STD_PROBE).is_file():
        raise ValueError(f'missing std probe source: {STD_PROBE}')
    shutil.rmtree(tree)
    shutil.rmtree(home)


def against_main(args):
    sys.path[:0] = [str(ROOT / 'tools')]
    from shared_host import SHARED_HOST

    if os.environ.get('KOVA_HEAVY_TOKEN') or os.environ.get('KOVA_HEAVY_QUIET'):
        raise ValueError('do not wrap --main in heavy.sh; the oracle queues its own work')
    if args.measure:
        if not SHARED_HOST:
            raise ValueError('--measure requires the shared host timing core')
        # Explicit modes in heavy.sh either give this setup or fail without timing.
        isolation = {'0': 'affinity-only', '1': 'isolated', 'tight': 'tight-isolation'}.get(
            os.environ.get('KOVA_BENCH_MODE'))
        if isolation is None:
            raise ValueError('--measure requires KOVA_BENCH_MODE=0, 1 or tight; auto can fall back to affinity only')
    os.umask(0o022)
    pins = controls()

    def git_revision(ref):
        return subprocess.check_output(['git', '-C', ROOT, 'rev-parse', '--verify', '--end-of-options', ref],
                                       env=pins, text=True).strip()

    sha = git_revision(f'{args.main}^{{commit}}')
    tree = git_revision(f'{sha}^{{tree}}')
    score = [str(p.relative_to(ROOT)) for p in scoreboard()]
    base = args.store.absolute()
    if base.is_symlink():
        raise ValueError(f'baseline store must not be a symlink: {base}')
    base = base.resolve()
    branch = args.left.resolve(strict=True) if args.left else None
    if branch is not None and branch.is_relative_to(base):
        raise ValueError('branch install must live outside the baseline store')
    # Zig's global cache accelerates builds; its location is fixed for all callers.
    zig_cache = str(Path(pwd.getpwuid(os.geteuid()).pw_dir) / '.cache/zig')
    with baseline.locked_store(base) as (work, lease):
        metadata = dict(commit=sha, tree=tree, mode=args.baseline_mode, recorder=args.recorder_option,
                        controls=pins, host=baseline.host_inputs(pins | {'ZIG_GLOBAL_CACHE_DIR': zig_cache}),
                        workspace=str(work), packages=score, python=sys.version, shared_host=SHARED_HOST,
                        recipe=[baseline.file_digest(ROOT / f'tools/{name}') for name in
                                ('selfhost/oracle.py', 'selfhost/baseline.py', 'selfhost/compare.py', 'heavy.sh')])
        commit = base / sha
        commit.mkdir(exist_ok=True)
        key = baseline.digest(metadata)
        baseline.prune(base, commit, baseline.KEEP_COMMITS)
        baseline.prune(commit, commit / key, baseline.KEEP_VARIANTS)
        stored = baseline.get(commit, key, work / 'stage', metadata, lambda dest: baseline_build(
            sha, args.baseline_mode, args.recorder_option, work, dest, score, lease, SHARED_HOST, zig_cache))
        os.utime(commit)
        install_dir = stored / 'install/bin'
        fixtures = stored / 'fixtures'
        runner = install_dir / 'cases'
        print(f'main baseline install: {install_dir / "kova"}', flush=True)

        def capture(source, output, sidecars, boundary, validate):
            request = work / 'request.json'
            request.write_text(json.dumps([lease, str(source), str(runner), str(fixtures),
                                           [str(fixtures / p) for p in score], str(work / 'lane'),
                                           str(output), sidecars, boundary, validate]))
            kind = 'measure' if boundary == 'measure' else 'cases'
            subprocess.run(queued(kind, SHARED_HOST, pins, sys.executable, '-BS', __file__, '--_capture', request),
                           check=True, pass_fds=(lease,))

        ok = True
        for sidecars in std_lanes(args.sidecars):
            lane = 'installed' if sidecars else 'absent'
            print(f'== std sidecars: {lane} ==', flush=True)
            left = baseline.get(stored, f'{lane}-{args.boundary}', work / 'stage',
                                dict(sidecars=lane, boundary=args.boundary),
                                lambda dest: capture(install_dir / 'kova', dest, sidecars, args.boundary, True))
            if branch:
                right = work / 'branch'
                right.mkdir()
                capture(branch, right, sidecars, args.boundary, False)
                ok &= compare_suite(fixtures, [fixtures / p for p in score], left, right, args.boundary)
                shutil.rmtree(right)
            if args.measure:
                perf = shutil.which('perf', path=pins['PATH'])
                if not perf:
                    raise ValueError('perf is required for cold counts')
                generator = ROOT / 'bench/build_scale/gen.py'
                timing = dict(sidecars=lane, perf=baseline.tool_files([(perf, 0)]),
                              generator=baseline.file_digest(generator), isolation=isolation)
                # Keep only the current measurement configuration per std lane.
                name = f'{lane}-measure-{baseline.digest(timing)}'
                for entry in stored.glob(f'{lane}-measure-*'):
                    if entry.name != name:
                        shutil.rmtree(entry)
                measured = baseline.get(stored, name, work / 'stage', timing,
                                        lambda dest: capture(install_dir / 'kova', dest, sidecars, 'measure', True))
                print(f'cold instructions ({lane}, {isolation}):', flush=True)
                print((measured / 'instructions.json').read_text(), end='', flush=True)
        return int(not ok)


def std_lanes(mode):
    return {'absent': [False], 'installed': [True], 'both': [False, True]}[mode]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('left', type=Path, nargs='?', help='first install, or branch install with --main')
    parser.add_argument('right', type=Path, nargs='?', help='second install (without --main)')
    parser.add_argument('--main', metavar='COMMIT', help='reuse a capture of this commit against the branch install')
    parser.add_argument('--baseline-mode', choices=('Debug', 'ReleaseFast'), default='ReleaseFast')
    parser.add_argument('--recorder-option', metavar='NAME', help='build main with -DNAME=true')
    parser.add_argument('--store', type=Path, default=STORE, help='private local baseline store')
    parser.add_argument('--measure', action='store_true',
                        help='also capture main cold instruction counts (requires KOVA_BENCH_MODE=0, 1 or tight)')
    parser.add_argument('--smoke', action='store_true', help='compare only the fixed front-end sample')
    parser.add_argument('--formatter', type=Path, help='standalone formatter instead of the right check adapter')
    parser.add_argument('--boundary', choices=('front-end', 'command', 'emission', 'placement', 'all'))
    parser.add_argument('--sidecars', choices=('absent', 'installed', 'both'), default='both')
    parser.add_argument('--runner', type=Path, default=ROOT / 'zig-out/bin/cases')
    parser.add_argument('--filter', default='', help='substring of a case path')
    parser.add_argument('--scoreboard', action='store_true', help='also compare the scoreboard packages')
    parser.add_argument('--packages-only', action='store_true', help='omit the case corpus')
    parser.add_argument('--package', action='append', type=Path, default=[])
    parser.add_argument('--jobs', type=int, choices=(1, 2, 3), default=1)
    parser.add_argument('--scratch', type=Path, help='parent for the disposable comparison directory')
    args = parser.parse_args()
    if args.main:
        args.boundary = args.boundary or 'command'
        if (args.right or args.smoke or args.formatter or args.filter or args.packages_only or args.package
                or args.scratch or args.runner != ROOT / 'zig-out/bin/cases' or args.jobs != 1
                or args.boundary not in ('command', 'emission', 'placement')):
            parser.error('--main uses the named commit’s complete cases, scoreboard and runner; '
                         'use two installs for custom inputs or front-end comparisons')
        if args.recorder_option and not re.fullmatch(r'internal-[a-z0-9-]+', args.recorder_option):
            parser.error('--recorder-option must name an internal-* build option')
        if args.measure and (sys.platform != 'linux' or args.baseline_mode != 'ReleaseFast'):
            parser.error('--measure requires a Linux ReleaseFast baseline')
        return against_main(args)
    if not args.left or not args.right:
        parser.error('give two installs, or use --main COMMIT with an optional branch install')
    if args.measure or args.recorder_option or args.store != STORE or args.baseline_mode != 'ReleaseFast':
        parser.error('baseline options require --main')
    args.boundary = args.boundary or 'all'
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
        for sidecars in std_lanes(args.sidecars):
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
                for boundary in ('command', 'emission', 'placement') if args.boundary == 'all' else (args.boundary,):
                    if boundary == 'placement' and not case_paths:
                        def observe(side, _):
                            placement_probe(side, side.runtime / 'receipts')

                        list(pairs(copies, lane, observe))
                        report = Report('placement probes')
                        placement_probes(report, [lane / f'receipts-{i}' for i in range(2)])
                        ok &= report.finish()
                    if case_paths:
                        ok &= cases(copies, lane / f'case-{boundary}', runner, case_paths, args.jobs, boundary)
                    if paths:
                        ok &= packages(copies, lane / f'package-{boundary}', paths, boundary)
    return 0 if ok else 1


if __name__ == '__main__':
    try:
        if len(sys.argv) == 3 and sys.argv[1] == '--_capture':
            baseline_worker(Path(sys.argv[2]))
        else:
            sys.exit(main())
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f'oracle: {error}')
