"""Compare body checkers on native cases, std, compiler and example programs.

Run at the source root: python3 tools/gate/checker_compare.py OUT
OUT must be new. Default: build from the pinned seed with current native assets.
Use --kova to test an already installed compiler.
"""

import argparse
from collections import Counter
from dataclasses import dataclass
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory

import case_cache
import case_files
import case_watch
import check_cases
import chunks
from checker_records import Allowed, Summary
import verdicts
import verify_switch
import cread
from shared_host import SHARED_HOST


ROOT = verify_switch.ROOT


def queued(token, *command, **options):
    queue = [ROOT / 'tools/heavy.sh', token, '--'] if SHARED_HOST else []
    subprocess.run([*queue, *command], check=True, **options)


def install(binary, runtime):
    # Reuse an installation's matching std images, but bind the new driver and
    # regenerate all pins on the disposable copy, not in the original install.
    assets = binary.with_name('kova-runtime')
    snapshot = assets / 'snapshot'
    shutil.copytree(runtime, assets)
    for path in (assets, snapshot):
        path.chmod(0o755)
    for name in ('driver', 'seal', 'headers', 'runtime', 'sources'):
        (snapshot / name).unlink(missing_ok=True)
    commit = assets / 'commit'
    commit.unlink(missing_ok=True)
    commit.write_bytes(subprocess.check_output(['git', 'rev-parse', 'HEAD']).strip())
    verify_switch.bind_driver(binary, assets)
    verify_switch.pin_files(assets, snapshot, verify_switch.std_inputs(snapshot), distribution=True)
    for path in [*assets.rglob('*'), assets, binary]:
        path.chmod(path.stat().st_mode & ~0o222)


def compiler_env():
    return cread.tool_env(cread.release_env(ROOT, case_files.HOST))


def compiler(args, release=False):
    out = args.out
    out.mkdir()
    subject = args.subject or Path('compiler')
    shutil.copytree(subject, out / 'compiler', ignore=shutil.ignore_patterns('kova-out'))
    if args.kova:
        return args.kova.resolve(strict=True)
    if not args.builder:
        # Bootstrap owns its candidate tokens and builds runtime objects as
        # well as std images. A source snapshot alone cannot update the ABI.
        sha = subprocess.check_output(['git', 'rev-parse', 'HEAD'], text=True).strip()
        binary, _ = verify_switch.bootstrap(ROOT, out / 'native', sha, mode='fast',
                                            cross=not (args.check_only or args.packages_only))
        return binary
    source = out / 'compiler'
    if args.subject:
        source = out / 'builder/compiler'
        shutil.copytree('compiler', source, ignore=shutil.ignore_patterns('kova-out'))
    binary = out / 'bin/kova'
    flags = ['--release'] if release else []
    with (out / 'builder.log').open('w') as log:
        queued('build' if release else 'candidate', args.builder.resolve(strict=True), 'build', *flags,
               f'--out-dir={binary.parent}', source / 'cmd/kova', cwd=out, stdout=log, stderr=subprocess.STDOUT,
               env=dict(os.environ, KOVA_CHECKER='old', **compiler_env()))
    install(binary, args.runtime or args.builder.resolve().with_name('kova-runtime'))
    return binary


def options(description, *, require_driver=True):
    parser = argparse.ArgumentParser(description=description)
    parser.add_argument('out', type=Path)
    source = parser.add_mutually_exclusive_group(required=require_driver)
    source.add_argument('--builder', type=Path, help='installed native compiler for the source build')
    source.add_argument('--kova', type=Path, help='installed compiler to test; do not rebuild')
    parser.add_argument('--subject', type=Path, help='alternative compiler directory to check and build')
    parser.add_argument('--runtime', type=Path, help='matching kova-runtime (default: next to builder)')
    return parser


@dataclass
class CompareCase:
    run: check_cases.Run
    logs: Path
    mode: str

    def __call__(self, case, work):
        # The watchdog runs this in a separate process. Actions within a case
        # are serial and append to that case's log; never share across workers.
        os.environ.update(KOVA_CHECKER=self.mode, KOVA_CHECKER_DIFF=str(self.logs / case.name))
        if self.run.mode == 'ordinary' and chunks.diagnostic_only(case):
            os.environ['CC'] = 'gcc'
        return self.run(case, work)


def cases(args, summary, allowed):
    # Fixtures observe the host linker and search paths in error messages.
    # Do not let the compiler's C reader and fast linker leak into snapshots.
    for key in ('CC', 'CPATH', 'LIBRARY_PATH'):
        os.environ.pop(key, None)
    if linker := os.environ.get('KOVA_TOOL_LINKER_DIR'):
        os.environ['PATH'] = os.pathsep.join(p for p in os.get_exec_path() if p != linker)
    paths = sorted(case for subject in case_files.directories(ROOT / 'tests/cases')
                   for case in case_files.directories(subject)
                   if not args.filter or re.search(args.filter, f'{subject.name}/{case.name}'))
    if not paths or len({p.name for p in paths}) != len(paths):
        raise ValueError('empty case selection or duplicate case name')
    failures = 0
    for mode in (['check'] if args.check_only else ['check', 'ordinary']):
        logs = args.out / mode
        logs.mkdir()
        with TemporaryDirectory() as tmp, (args.out / (mode + '.txt')).open('w') as report:
            shared = case_cache.warm(args.kova, paths, Path(tmp), mode)
            run = check_cases.Run(args.kova, shared, mode, None, None, {}, False)
            skipped = failed = 0
            for case, result in case_watch.guarded(args.jobs, paths, CompareCase(run, logs, args.mode)):
                status, message = 'fail', 'case worker failed'
                if result:
                    (row, _, message), _ = result
                    status = row['status']
                skipped += status == 'not-run'
                failed += status == 'fail'
                print(case.name, status, message, file=report, flush=True)
                allowed.ran.add((case.name, mode))
                path = logs / case.name
                if path.exists():
                    summary.add(mode, f'{mode}/{case.name}', allowed.filter(case.name, mode, path))
            print(mode, len(paths), 'cases;', skipped, 'skipped;', failed, 'failed', flush=True)
            failures += failed
    return failures + fixes(args, allowed, {p.name: p for p in paths})


def edited(case, edit):
    """Apply one edit, {file: pieces}, to a case's sources."""
    for file, pieces in edit.items():
        path = case / file
        data = path.read_bytes()
        end = len(data)
        for start, stop, text in sorted(pieces, reverse=True):
            if not 0 <= start <= stop <= end:
                raise ValueError(f'{file}: {start}..{stop} overlaps or is outside the file')
            data = data[:start] + text.encode() + data[stop:]
            end = start
        path.write_bytes(data)


def reported(kova, case, work):
    """Count each (file, code) the reference reports, as an error or as one no test reaches."""
    tmp = work / 'tmp'
    tmp.mkdir()
    env = dict(case_files.environment(case, tmp, os.environ.get('CC', '').split() or ['cc']), KOVA_CHECKER='old')
    # Without --release an edit that needs reformatting can't hide the other errors.
    out = subprocess.run([kova, 'check', case_files.target(case)], cwd=case, env=env, timeout=300,
                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT).stdout.decode(errors='replace')
    return Counter(re.findall(r'^(\S[^\n]*?):\d+:\d+: (?:error|warning)\[([a-z0-9-]+)\]', out, re.M)), out


def fixes(args, allowed, paths):
    """Each reworded first error's edit must apply and remove that error.

    Errors that show up afterwards may have been hidden by the first one, so a
    reviewer reads them."""
    failures = 0
    done = {}
    for (name, mode, key, code, source), pieces in allowed.edits.items():
        edit = {}
        for file, start, end, text in pieces:
            edit.setdefault(file, set()).add((start, end, text))
        identity = name, code, source, tuple(pieces)
        if identity not in done:
            problem = revealed = ''
            with TemporaryDirectory() as tmp:
                counts = []
                for step in ('before', 'after'):
                    work = Path(tmp) / step
                    work.mkdir()
                    case = work / name
                    shutil.copytree(paths[name], case, symlinks=True)
                    try:
                        if step == 'after':
                            edited(case, edit)
                        counts.append(reported(args.kova, case, work))
                    except (OSError, ValueError, subprocess.TimeoutExpired) as error:
                        problem = f'{step}: {error}'
                        break
                if not problem:
                    (before, _), (after, out) = counts
                    if after[source, code] >= before[source, code]:
                        problem = 'the error is still there\n' + out
                    elif new := after - before:
                        revealed = f'READ: error gone, but these are new: {sorted(new)}\n{out}'
            done[identity] = problem, revealed
        problem, revealed = done[identity]
        allowed.blocks.append(f'##### {name} {mode} edit {key} {code}: ' + (problem or revealed or 'applies, error gone') + '\n')
        if problem:
            print('BAD EDIT', name, mode, key, code, problem.splitlines()[0], flush=True)
            failures += 1
    return failures


def packages(args, summary, allowed):
    out = args.out
    shutil.copytree('lib/std', out / 'lib/std')
    programs = [('compiler', 'compiler', ['build', '--out-dir=product', 'compiler/cmd/kova']),
                ('std', 'std', ['check', '--std=lib/std', 'lib/std'])]
    examples = [p.parent for p in Path('bench').rglob('kova/kova.toml') if 'kova-out' not in p.parts]
    examples.extend(Path('bench/native_fixtures').glob('*/main.kova'))
    for target in sorted(examples):
        package = target if target.is_dir() else target.parent
        shutil.copytree(package, out / package, ignore=shutil.ignore_patterns('kova-out'))
        programs.append(('examples', '-'.join(package.parts), ['check', str(target)]))
    failures = 0
    for group, label, command in programs:
        log = out / (label + '.tsv')
        with (out / (label + '.log')).open('w') as output:
            result = subprocess.run([args.kova, *command], cwd=out, stdout=output, stderr=subprocess.STDOUT,
                                    env=dict(os.environ, KOVA_CHECKER=args.mode, KOVA_CHECKER_DIFF=str(log),
                                             **(compiler_env() if group == 'compiler' else {})))
        # A trap run records fallbacks only, so an empty log is its best result.
        if result.returncode or (args.mode == 'compare' and (not log.exists() or not log.stat().st_size)):
            print('FAIL', label, 'exit', result.returncode, 'or missing records', flush=True)
            failures += 1
        elif verdicts.UNCHECKED in (out / (label + '.log')).read_text(errors='replace'):
            print('FAIL', label, 'has a body the checker could not decide', flush=True)
            failures += 1
        if log.exists():
            summary.add(group, label, allowed.filter(label, 'package', log))
    return failures


def main():
    parser = options(__doc__, require_driver=False)
    parser.add_argument('--filter', help='only cases matching this subject/name regular expression')
    parser.add_argument('--mode', choices=('compare', 'trap'), default='compare',
                        help='trap: publish from the new engine alone and record each fallback')
    parser.add_argument('--check-only', action='store_true', help='omit ordinary test and run actions')
    parser.add_argument('--packages-only', action='store_true', help='omit cases')
    parser.add_argument('--later', type=Path, help='reviewed bodies whose reports differ after the first error (TSV)')
    parser.add_argument('--union', type=Path, help='reviewed C union bodies only the new checker refuses (TSV)')
    parser.add_argument('--wording', type=Path, help='reviewed bodies whose first error says the same in other words (TSV)')
    parser.add_argument('--jobs', type=int, default=chunks.CASE_JOBS, help='case workers; more than %(default)s only off a shared host')
    parser.add_argument('--worker', action='store_true', help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.runtime and not args.builder:
        parser.error('--runtime requires --builder')
    if args.packages_only and args.filter:
        parser.error('cannot filter cases with --packages-only')
    args.out = args.out.resolve()
    os.environ['KOVA_CACHE'] = '0'
    if not args.worker:
        kova = compiler(args)
        flags = [f'--jobs={args.jobs}', '--mode', args.mode, *(['--filter', args.filter] if args.filter else [])]
        if args.check_only:
            flags.append('--check-only')
        if args.packages_only:
            flags.append('--packages-only')
        for name in ('later', 'union', 'wording'):
            if path := getattr(args, name):
                flags += [f'--{name}', path.resolve(strict=True)]
        try:
            queued('cases', sys.executable, '-B', __file__, args.out, '--worker', '--kova', kova, *flags)
        except subprocess.CalledProcessError:
            return 1
        return 0
    summary = Summary()
    allowed = Allowed(args.later, args.union, args.wording)
    failures = 0 if args.filter else packages(args, summary, allowed)
    if not args.packages_only:
        failures += cases(args, summary, allowed)
    failures += allowed.finish(args.out, not (args.filter or args.check_only or args.packages_only))
    summary.report()
    if args.mode == 'compare' and not summary.jobs:
        raise ValueError('no body records; check compiler and case selection')
    return int(bool(failures or summary.differences))


if __name__ == '__main__':
    sys.exit(main())
