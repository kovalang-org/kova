#!/usr/bin/env python3
"""Collect development compiler evidence. Never change source, baselines or the default compiler."""
import argparse
from collections import Counter
import csv
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import signal
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
PY = [sys.executable, '-B']
sys.path.insert(0, str(ROOT / 'tools'))
import cread  # noqa: E402
import native_assets  # noqa: E402
import seed_build  # noqa: E402
from shared_host import SHARED_HOST  # noqa: E402


def require(ok, message):
    if not ok:
        raise ValueError(message)


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def run(root, *args, **kwargs):
    print('+', shlex.join(map(str, args)), flush=True)
    subprocess.run(args, cwd=root, check=True, **kwargs)


def std_inputs(root):
    std = root / 'lib/std'
    return [(os.fsencode(p.relative_to(std)), p.read_bytes())
            for p in sorted(std.rglob('*'), key=os.fsencode) if p.is_file()]


def bind_std(assets, inputs):
    """Bind the producer's build ID to the external sources once, at install time."""
    builds = set()
    for index in assets.glob('*/runtime-*.idx'):
        with index.open('rb') as stream:
            stream.seek(8)
            builds.add(stream.read(32))
    require(len(builds) == 1, 'missing or inconsistent runtime build identities')
    build = builds.pop()
    require(len(build) == 32, 'short runtime index')
    # store::KeyBuilder followed by sorted, root-relative name/content pairs.
    digest = hashlib.sha256()

    def add(data):
        digest.update(len(data).to_bytes(8, 'little'))
        digest.update(data)

    for field in (b'kova store/v2', build, b'std inputs', b'1'):
        add(field)
    for name, data in inputs:
        add(name)
        add(data)
    (assets / 'std.inputs').write_bytes(build + digest.digest())


def reference_build(*, portable=False):
    # Bootstrap and fast's separate release prefix must request the same shared install.
    return ['zig', 'build', 'install', 'cases-runner', '-Doptimize=ReleaseFast',
            *(['-Dcpu=baseline'] if portable else []), '--summary', 'line']


def zig_environment(env):
    # Do not pass native link settings to Zig or include them in its shared install key.
    return {k: v for k, v in env.items() if k != 'KOVA_TOOL_LINKER_DIR'}


def assets(binary):
    return seed_build.sources(binary.with_name('kova-runtime').resolve(strict=True))


def runtime(root, prefix):
    bin_dir = prefix / 'bin'
    assets = bin_dir / 'kova-runtime'
    record = (assets / 'std.inputs').read_bytes()
    require(len(record) == 64, 'invalid std input record')
    identity = record[:32]
    return dict(KOVA_SELFHOST_RUNTIME_BIN=str(bin_dir), KOVA_SELFHOST_RUNTIME_ID=identity.hex(),
                KOVA_SELFHOST_STD_PREFIX=str(assets / 'std-prefix.image'), KOVA_SELFHOST_STD_SOURCE=str(root / 'lib/std'))


class BootstrapFailure(ValueError):
    """A compiler build or product check failed, not the setup of its tools."""


def install_reference(root, prefix, *, portable=False, queue=(), environment=None):
    snapshot = std_inputs(root)
    run(root, *PY, 'tools/shared_build.py', '--into', prefix, *queue,
        *reference_build(portable=portable), env=zig_environment(environment or os.environ))
    print('reference', digest(prefix / 'bin/kova'), flush=True)
    require(snapshot == std_inputs(root), 'std changed during install')
    bind_std(prefix / 'bin/kova-runtime', snapshot)


def export_install(out, dest, sha):
    # Workers take C, not A, and get their complete target runtime separately.
    dest.mkdir()
    (dest / 'dev/bin').mkdir(parents=True)
    (out / 'rebuild/bin/kova').rename(dest / 'dev/bin/kova')
    (out / 'builder.txt').rename(dest / 'builder.txt')
    (dest / 'source').write_text(sha)


def import_install(root, dest, sha):
    require((dest / 'source').read_text() == sha, 'wrong bootstrap commit')
    binary, prefix = dest / 'dev/bin/kova', dest.parent / 'zig-reference'
    require((prefix / 'source').read_text() == sha, 'wrong reference commit')
    builder = (dest / 'builder.txt').read_text().strip()
    require(builder.endswith(' C=' + digest(binary)), 'wrong development compiler')
    binary.with_name('kova-runtime').symlink_to(prefix / 'bin/kova-runtime')
    return binary, runtime(root, prefix)


def bootstrap(root, out, source, *, mode, compare=False, queue_log=None, portable=False,
              compiler_mode='development'):
    """Keep all inputs fixed across the system-linked development builds."""
    require(mode in ('fast', 'main', 'hosted', 'reference'), f'unknown bootstrap mode: {mode}')
    require(compiler_mode == 'development' or (mode == 'fast' and compiler_mode == 'release'),
            'only fast can request a release compiler')
    require(not os.environ.get('KOVA_SELFHOST_CHECKER'), 'remove checker override; test the default dispatch')
    out.mkdir()
    prefix = out / 'reference'
    try:
        deps = cread.compiler_env(root, 'linux-x86_64', prefix)
    except SystemExit as exc:
        raise BootstrapFailure(str(exc)) from exc

    def queue(kind):
        return [root / 'tools/heavy.sh', kind, '--'] if SHARED_HOST else []

    environment = os.environ | ({'KOVA_SELFHOST_QUEUE_LOG': str(queue_log)} if queue_log else {})
    shutil.copytree(root / 'compiler', out / 'input', ignore=shutil.ignore_patterns('kova-out'))
    shutil.copytree(out / 'input', out / 'compiler')

    def check(name, *args, **kwargs):
        try:
            run(out, *args, **kwargs)
        except subprocess.CalledProcessError as exc:
            # diff and cmp reserve 1 for a difference; higher codes mean trouble running the check.
            code = exc.returncode
            if args[0] in ('diff', 'cmp'):
                if code != 1:
                    raise
            elif not 0 < code <= 125:
                # A direct child reports -signal; a shell wrapper can report 128 + signal.
                crash = -code if code < 0 else code - 128
                if crash not in (signal.SIGABRT, signal.SIGSEGV, signal.SIGILL, signal.SIGBUS, signal.SIGFPE, signal.SIGTRAP):
                    raise
            raise BootstrapFailure(f'{name}: {exc}') from exc

    def build(driver, name, env, command='kova', **options):
        dest = out / name / 'bin'
        dest.mkdir(parents=True)
        if mode in ('main', 'hosted') and name in ('self', 'rebuild'):
            work = dest.parent / 'work'
            work.mkdir()
            env = dict(env, HOME=str(work), TMPDIR=str(work))
        with (out / (name + '.log')).open('w') as log:
            # Queue as the caller, then enter the isolated build environment.
            isolate = []
            if mode != 'reference':
                isolate = ['/usr/bin/env', '-i', *(f'{k}={v}' for k, v in env.items())]
            flags = ['--release'] if compiler_mode == 'release' else []
            check(name, *queue('candidate'), *isolate, driver, 'build', *flags, f'--out-dir={dest}',
                  f'compiler/cmd/{command}',
                  env=environment if isolate else env | options, stdout=log, stderr=subprocess.STDOUT)
            binary = dest / command
            if not binary.is_file() or not binary.stat().st_size:
                raise BootstrapFailure(f'missing product: {binary}')
            # Older builders leave the ID reservation empty. Use the
            # newly linked driver's own post-link operation before storage.
            if (name == 'dev' and mode != 'reference') or name in ('seed', 'reference-compiler'):
                staged = dest / 'identified'
                check(name, *queue('candidate'), *isolate, binary, '--internal-finish-compiler', staged,
                      env=environment if isolate else env | options, stdout=log, stderr=subprocess.STDOUT)
                if not staged.is_file() or not staged.stat().st_size:
                    raise BootstrapFailure(f'missing identified product: {binary}')
                staged.replace(binary)
        check(name, 'diff', '-qr', 'input', 'compiler')
        print(name, digest(binary), flush=True)
        return binary

    if mode != 'reference':
        pin = seed_build.PUBLIC_PIN if mode == 'hosted' else seed_build.PIN
        binary, builder, metadata, seed_env = seed_build.candidate(root, out, build, deps, compiler_mode, pin)
        print(builder, flush=True)

    zig = prefix / 'bin/kova'
    if mode in ('fast', 'hosted'):
        snapshot = std_inputs(root)
        native_assets.install(root, prefix, binary, metadata, seed_env, queue('candidate'), environment)
        require(snapshot == std_inputs(root), 'std changed during install')
        bind_std(prefix / 'bin/kova-runtime', snapshot)
    else:
        install_reference(root, prefix, portable=portable, queue=queue('build'), environment=environment)
    inputs = runtime(root, prefix)
    if mode in ('main', 'hosted'):
        env = dict(inputs, **deps, PATH=f'{out}/work:/usr/bin', LC_ALL='C')
    if mode == 'reference':
        env = cread.tool_env(environment | inputs | deps)
        binary = build(zig, 'seed', env)
        builder = f'builder: reference sha256={digest(zig)}'
    generations = f'A={digest(binary)}'
    if mode != 'fast':
        if compare:
            fmt = build(binary, 'formatter', env, 'kova_format')
            ref = build(zig, 'reference-formatter', env, 'kova_format', KOVA_INTERNAL_NO_STD_PACK='1')
            run(out, 'cmp', fmt, ref)
        first = build(binary, 'self', env)
        if compare:
            ref = build(zig, 'reference-compiler', env, KOVA_INTERNAL_NO_STD_PACK='1')
            run(out, 'cmp', first, ref)
        last = build(first, 'dev' if mode == 'reference' else 'rebuild', env)
        check('compiler fixpoint', 'cmp', first, last)
        generations += f' B={digest(first)} C={digest(last)}'
        if mode in ('reference', 'hosted'):
            binary = last
    binary.with_name('kova-runtime').symlink_to(prefix / 'bin/kova-runtime')
    if compare:
        run(root, *queue('test'), 'bash', 'compiler/tests/std_assets/stale.sh',
            env=dict(env, KOVA=str(binary), TMPDIR=str(out)))
    label = f' mode={compiler_mode}' if mode == 'fast' else ''
    identity = f'compiler: {binary}{label} sha256={digest(binary)} source={source}'
    print(identity, flush=True)
    (out / 'compiler.txt').write_text(identity + '\n')
    (out / 'builder.txt').write_text(f'{builder} {generations}\n')
    require(inputs == runtime(root, prefix), 'runtime changed during bootstrap')
    return binary, inputs


def actions(rows):
    result = {}
    for unit, name in [('action', 'commands.tsv'), ('evidence', 'cases.tsv')]:
        path = rows / name
        print(path, digest(path))
        counts = Counter()
        with path.open(newline='') as f:
            for r in csv.DictReader(f, delimiter='\t', strict=True):
                key = (unit, r['case'], r['command'], r['fixture'], r['occurrence'])
                verdict = r['verdict']
                require(key not in result and r['sidecars'] == 'absent' and verdict in
                        ('equal', 'unported', 'differs', 'reference-only skip'), f'invalid row {key}')
                result[key] = verdict
                counts[verdict] += 1
                if verdict == 'reference-only skip':
                    require(r['command'] == 'case' and r['detail'], f'unexplained skip {key}')
                    print('review skip:', r['case'], r['detail'])
        print(unit, dict(counts))
        require(counts['equal'], f'no equal rows in {path}')
    return result


def paired_actions(before):
    recursive = before / 'recursive'
    require(not (recursive / 'single-engine').exists(), 'need independent checker observations')
    modes = [mode for mode in ('frame', 'default') if (recursive / f'paired-{mode}').is_file()]
    require(len(modes) == 1, 'expected one paired checker receipt')
    mode, = modes
    stamp = (recursive / f'paired-{mode}').read_text().splitlines()
    require(len(stamp) == 7 and all(re.fullmatch('[0-9a-f]{40}', s) for s in stamp[:3]),
            'invalid paired checker receipt')
    tip, tree, checked = stamp[:3]

    def git(*args):
        return subprocess.check_output(['git', *args], cwd=ROOT, text=True).strip()

    require(git('rev-parse', tip + '^{tree}') == tree, 'paired source tree mismatch')
    source = git('show', tip + ':compiler/src/checker/check_package.kova')
    selector = '!= "frame"' if mode == 'frame' else '== "recursive"'
    require(f'env::get("KOVA_SELFHOST_CHECKER", io) {selector}' in source, 'not the dual checker source')
    print('paired source:', tip, 'tree:', tree, 'checked as:', checked)
    paths = git('ls-tree', '-r', '--name-only', tip, 'tests/cases').splitlines()
    cases = {'/'.join(p.parts[2:4]) for p in map(Path, paths) if len(p.parts) == 5 and p.name == 'expected.txt'}
    tables = ('commands.tsv', 'cases.tsv')
    require(all(not (before / name).samefile(recursive / name) for name in tables), 'reused checker rows')
    expected = [f'{label} {name} {digest(root / name)}'
                for label, root in [(mode, before), ('recursive', recursive)] for name in tables]
    require(expected == stamp[3:], 'paired row digests disagree')
    old, new = actions(before), actions(recursive)
    for rows in (old, new):
        for unit in ('action', 'evidence'):
            require({k[1] for k in rows if k[0] == unit} == cases, f'incomplete paired {unit} inventory')
    return old, new


def train(rows, before):
    current = actions(rows)
    with (rows / 'verdicts.tsv').open(newline='') as f:
        recorded = {tuple(r[:5]): r[5] for r in csv.reader(f, delimiter='\t') if r[0] in ('action', 'evidence')}
    require(current == recorded, f'{rows}: comparison and recorded verdict sets disagree')
    inventory = {str(p.parent.relative_to(ROOT / 'tests/cases')) for p in (ROOT / 'tests/cases').glob('*/*/expected.txt')}
    require({k[1] for k in current if k[0] == 'action'} == inventory, 'incomplete case inventory')
    failures = [k for k, v in current.items() if k[0] == 'action' and v in ('differs', 'unported')]
    require(not failures, f'{len(failures)} ordinary failures: {failures[:5]}')
    old, new = paired_actions(before)
    gaps = [k for k, v in old.items() if v == 'equal' and new.get(k) != 'equal']
    require(not gaps and 'differs' not in new.values(), f'engine: lost keys {gaps[:5]} or recursive differs')


def whole(sha, binary, env, out):
    expected = digest(binary)
    log = out / 'main.log'
    with log.open('w') as f:
        run(ROOT, *PY, 'tools/test.py', 'main', '--at', sha, '--candidate', binary, '-v',
            env=os.environ | env, stdout=f, stderr=subprocess.STDOUT)
    paths = re.findall(r'^Test receipts: (.+)$', log.read_text(errors='replace'), re.M)
    require(len(paths) == 1, 'no unique fresh receipt')
    directory = Path(paths[0])
    check_report(directory, sha, expected, str(binary))
    require(digest(binary) == expected, 'compiler changed during main')
    for name in ('plan.json', 'verdicts.json', 'REPORT.md'):
        shutil.copyfile(directory / name, out / name)


def check_report(directory, sha, expected, compiler):
    print(directory / 'REPORT.md')
    plan = json.loads((directory / 'plan.json').read_text())
    require(plan['candidate'] == sha and plan['options']['compiler'] == compiler and
            not any(plan['options'].get(k) for k in ('only', 'branch', 'full', 'reuse', 'reference_prefix')) and
            (directory / 'result').read_text().strip() == 'pass', 'wrong run or verdict')
    data = json.loads((directory / 'verdicts.json').read_text())
    required = {'core', 'kova-check', 'cases', 'cases-diagnostics', 'checking-heap', 'check-docs', 'c-table-parity', 'difftest'}
    for lane, lines in data['compilers'].items():
        for line in lines:
            if line.startswith('compiler: candidate '):
                require(f' sha256={expected} ' in line, f'{lane}: wrong compiler')
                if compiler == 'development':
                    require(line.endswith(f' source={sha}'), f'{lane}: wrong compiler source')
                if data['lanes'][lane][0] == 'pass':
                    required.discard(lane)
    require(not required, f'missing candidate passes: {sorted(required)}')
    require(any(line.startswith('compiler: zig-') for line in data['compilers']['core']), 'missing LLVM oracle')


def defaults(sha, fast):
    common = subprocess.check_output(['git', 'rev-parse', '--path-format=absolute', '--git-common-dir'],
                                     cwd=ROOT, text=True).strip()
    lines = fast.read_text().splitlines()
    compilers = [line for line in lines if line.startswith('note: compiler: ')]
    require(len(compilers) == 1 and any(
        line.startswith('PASS ') and ' · cases ' in line and ' · saved' not in line for line in lines),
        'need a fresh fast cases pass with provenance')
    match = re.search(r' sha256=([0-9a-f]{64}) source=' + sha +
                      r'(?: runtime=[0-9a-f]{64} assets=[0-9a-f]{64})?$', compilers[0])
    require(match, 'wrong fast compiler source')
    check_report(Path(common) / 'kova-test/main' / sha, sha, match[1], 'development')
    print('Default fast and main:', sha, match[1])


def write_environment(out, binary, runtime_env):
    deps = cread.compiler_env(ROOT, 'linux-x86_64', out / 'reference')
    env = cread.tool_env(dict(runtime_env, KOVA=str(binary), **deps))
    # Keep the sourcing shell's search path, not the one used to build the install.
    search = [shlex.quote(str(binary.parent))]
    if env.pop('PATH', None):
        search.append(shlex.quote(str(Path(os.environ['KOVA_TOOL_LINKER_DIR']).absolute())))
    exports = ''.join(f'export {k}={shlex.quote(v)}\n' for k, v in env.items())
    (out / 'env.sh').write_text(exports + 'export PATH=' + ':'.join(search) + ':"$PATH"\n')


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument('sha')
    p.add_argument('--published', type=Path, help='published comparison store, keyed by 12 hex digits')
    p.add_argument('--before', type=Path, help='paired checker rows with a default or frame receipt')
    p.add_argument('--out', type=Path, help='new directory outside the checkout')
    mode = p.add_mutually_exclusive_group()
    mode.add_argument('--bootstrap-only', action='store_true', help='build a local development install, not evidence')
    mode.add_argument('--plan', action='store_true')
    mode.add_argument('--rows-only', action='store_true')
    mode.add_argument('--defaults', type=Path, metavar='FAST_LOG', help='check default fast and main receipts only')
    a = p.parse_args()
    require(re.fullmatch('[0-9a-f]{9,40}', a.sha), 'give a main commit ID')
    sha = subprocess.check_output(['git', 'rev-parse', '--verify', a.sha + '^{commit}'], cwd=ROOT, text=True).strip()
    run(ROOT, 'git', 'merge-base', '--is-ancestor', sha, 'refs/heads/main')
    print(sha, 'published ordinary rows; pre-switch exact keys; formatter, compiler and rebuild cmp; main --candidate')
    print('Manual review required: dispatch removal, four witnesses, direct spellings, skips, semantic differences, defaults.')
    if a.plan:
        print('No execution. Full run requires --published STORE --before ROWS --out NEW_DIR')
        print('zig build install cases-runner -Doptimize=ReleaseFast; dev seed; formatter vs unpacked Zig;')
        print('self vs unpacked Zig; dev vs self; tools/test.py main --at', sha, '--candidate NEW_DIR/dev/bin/kova -v')
        return
    if a.defaults:
        defaults(sha, a.defaults)
        return
    require(platform.system() == 'Linux' and platform.machine() == 'x86_64', 'needs x86-64 Linux')

    def clean():
        require(subprocess.check_output(['git', 'rev-parse', 'HEAD'], cwd=ROOT, text=True).strip() == sha and
                not subprocess.check_output(['git', 'status', '--porcelain'], cwd=ROOT), 'need clean checkout at requested SHA')
        ignored = subprocess.check_output(['git', 'ls-files', '-oi', '--exclude-standard', 'compiler'], cwd=ROOT)
        require(not any(b'/kova-out/' not in p for p in ignored.splitlines()), 'ignored compiler inputs')

    clean()
    if a.bootstrap_only:
        require(a.out and not a.out.resolve().is_relative_to(ROOT), 'need new --out outside checkout')
        out = a.out.resolve()
        binary, env = bootstrap(ROOT, out, sha, mode='reference')
        clean()
        write_environment(out, binary, env)
        print('Development install only; no parity or suite verdict.')
        return
    require(a.published and a.before, 'need --published and --before')
    rows = a.published.resolve() / sha[:12] / 'rows'
    require(not rows.parent.is_symlink(), 'need published SHA directory, not a link')
    for path in (ROOT / 'compiler').rglob('*.kova'):
        for n, line in enumerate(path.read_text().splitlines(), 1):
            if '// stage0:' in line or 'KOVA_SELFHOST_CHECKER' in line:
                print('review dispatch/spelling:', path, n, line.strip())
    train(rows, a.before.resolve())
    if a.rows_only:
        print('Rows only; no builds or suite run.')
        return
    require(a.out and not a.out.resolve().is_relative_to(ROOT), 'need new --out outside checkout')
    require(not any(k.startswith(('KOVA_SELFHOST_', 'KOVA_INTERNAL_')) for k in os.environ), 'remove compiler overrides')
    out = a.out.resolve()
    binary, env = bootstrap(ROOT, out, sha, mode='reference', compare=True)
    clean()
    whole(sha, binary, env, out)
    clean()
    print('Automated comparisons complete; manual review still required.')


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, subprocess.CalledProcessError) as e:
        sys.exit(str(e))
