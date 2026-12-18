#!/usr/bin/env python3
"""Capture and replay native compiler seams with the original sources absent."""

import argparse
import hashlib
import json
import os
import pwd
import re
import shutil
import subprocess
import sys
from pathlib import Path

import baseline
from compare import difference
import oracle
from oracle import ROOT, STORE, Side, controls, pin_times, queued, require_local_links

SEAM_STORE = Path('/var/tmp') / f'kova-seams-{os.geteuid()}'
# Part of the store key instead of this harness's bytes. Bump it by hand when a change alters what a capture holds
# for the same install, input and flags: the commands or environment run() uses (including oracle.Side and
# oracle.pin_times), what it checks, or the files it keeps. A comment, a new check that every existing capture passes, or a new flag that defaults off needs no bump.
CAPTURE_FORMAT = 1
# Every other option is a capture flag: passed to the capture and, when set, part of the store key.
NOT_FLAGS = {'paths', 'main', 'lease'}


def equal(left, right):
    delta = difference(left, right)
    if delta:
        raise ValueError(f'{left} != {right}: {delta}')


def checker_lanes(path):
    header, *rows = path.read_bytes().splitlines(keepends=True)
    if header != b'checked-bodies\t3\n':
        raise ValueError(f'{path}: unknown checker receipt')
    lanes = []
    for row in rows:
        tag, lane, rest = row.split(b'\t', 2)
        if tag == b'lane':
            lanes.append(bytearray(header))
        if tag in (b'world', b'cache'):
            # Summary-store decisions belong to the command, not to the
            # checker replay, which has no store.
            continue
        if int(lane) != len(lanes) - 1:
            raise ValueError(f'{path}: bad checker lane order')
        lanes[-1] += tag + b'\t0\t' + rest
    return [bytes(lane) for lane in lanes]


def run(compiler, source, work, release, invalid, warm=False, archive=False, out_of_line=None, budget=False, pack=False,
        link_refused=False, no_prefix=False, plan_refused=False, library=False, *, all_mir=False, sanitize=False,
        test=False, in_place=False):
    # Bump CAPTURE_FORMAT when an edit here changes what a capture runs, checks or keeps.
    work.mkdir()
    target = str(source) if in_place else source.name
    # Apple's linker otherwise hashes its input objects' modification times
    # into the executable's UUID, so two system-linked builds never match.
    controls = {'ZERO_AR_DATE': '1'}
    if not pack:
        controls['KOVA_INTERNAL_NO_STD_PACK'] = '1'
    if no_prefix:
        # The library is produced from std's source instead of read from the
        # installed declarations image.
        controls['KOVA_INTERNAL_NO_STD_PREFIX_IMAGE'] = '1'
    if out_of_line:
        controls['KOVA_INTERNAL_OUT_OF_LINE'] = out_of_line
    if archive:
        # Exercise the real archive walk, not an observation-only fork of
        # the linker. Use the same deliberately unindexed install throughout.
        install = work / 'unindexed'
        install.mkdir()
        shutil.copy2(compiler, install / 'kova')
        shutil.copytree(compiler.parent / 'kova-runtime', install / 'kova-runtime',
                        ignore=shutil.ignore_patterns('runtime-*.idx'))
        compiler = install / 'kova'
    flags = ['--release'] if release else []
    if in_place:
        flags.append(f'--out-dir={work / "input"}')
    if sanitize:
        flags.append('--sanitize')
    # A library has no program to build (a package library builds nothing; a file without
    # `fn main` is refused), so its accepted `check` is the capture: the checker seam only.
    checking = invalid or library
    cmd = 'test' if test else 'check' if checking else 'build'
    if test:
        flags += ['--no-cache', '--seed=1']

    def fresh():
        for leaf in ('env', 'input'):
            if (work / leaf).exists():
                shutil.rmtree(work / leaf)
        (work / 'env').mkdir()
        return Side(compiler, work / 'env', work)

    def observe(receipt):
        return {
            'KOVA_INTERNAL_CHECKED_BODIES': str(receipt / 'bodies.tsv'),
            'KOVA_INTERNAL_CORE_GRAPHS': str(receipt / 'graphs.tsv'),
            'KOVA_INTERNAL_CORE_GRAPH_ROWS': str(receipt / 'graphs.rows'),
        }

    def recording(receipt):
        env = observe(receipt) | {'KOVA_INTERNAL_SEAM_FIXTURES': str(receipt)}
        if all_mir:
            env['KOVA_INTERNAL_SEAM_ALL_MIR'] = '1'
        return env

    def command(side, *args, extra=None):
        return side(*args, extra=controls | (extra or {}))

    def ok(result, label):
        if result.returncode:
            raise ValueError(f'{label}: {result.returncode}\n{result.stderr.decode(errors="replace")}')

    for name in ('plain', 'one', 'two'):
        receipt = work / name
        receipt.mkdir()
        side = fresh()
        if not in_place:
            dst = side.cwd / target
            if source.is_dir():
                shutil.copytree(source, dst, symlinks=True)
            else:
                shutil.copy2(source, dst)
            pin_times(dst)
        extra = {} if name == 'plain' else recording(receipt)
        if warm and name != 'plain':
            # A hosted run populates image summaries and hosted fragments.
            # Repeat to prove a fragment hit does not materialize a body.
            prime = command(side, 'run', target)
            hit = receipt / 'hit.tsv'
            again = command(side, 'run', target, extra={
                'KOVA_INTERNAL_CACHE_STATS': '1', 'KOVA_INTERNAL_CHECKED_BODIES': str(hit),
            })
            equal((prime.returncode, prime.stdout), (again.returncode, again.stdout))
            verify_warm(again.stderr, hit, hit_only=True)
            # Change image form, not source. The check must still hit, but
            # a hosted fragment cannot satisfy the written image.
            result = command(side, cmd, *flags, target, extra=extra | {'KOVA_INTERNAL_CACHE_STATS': '1'})
            verify_warm(result.stderr, receipt / 'bodies.tsv', hit_only=False)
            # Count lines are only an explicit diagnostic control for this lane.
            result.stderr = b''.join(line for line in result.stderr.splitlines(keepends=True)
                                     if not line.startswith((b'fragment cache:', b'package world:')))
        else:
            result = command(side, cmd, *flags, target, extra=extra)
        outcome = result.returncode, result.stdout, result.stderr
        if name == 'plain':
            if result.returncode != (invalid or link_refused or plan_refused):
                raise ValueError(f'{source}: {result.returncode}\n{result.stdout!r}\n{result.stderr!r}')
            plain = outcome
            products = []
            if not checking and not test and not link_refused and not plan_refused:
                products = [Path(line) for line in result.stdout.decode().splitlines()]
                for i, product in enumerate(products):
                    shutil.copy2(side.cwd / product, receipt / f'product-{i}')
        else:
            equal(plain, outcome)
            for i, product in enumerate(products):
                equal(work / f'plain/product-{i}', side.cwd / product)
    expected, other = work / 'one', work / 'two'
    equal(sorted(p.name for p in expected.iterdir()), sorted(p.name for p in other.iterdir()))
    for p in expected.iterdir():
        equal(p, other / p.name)
    receipt = work / 'replay'
    receipt.mkdir()
    side = fresh()
    for failure in expected.glob('*.failed'):
        raise ValueError(f'{failure.name}: {failure.read_text()}')
    required = {mode for mode, enabled in (('all-mir', all_mir), ('sanitize', sanitize)) if enabled}
    if required:
        images = sorted(expected.glob('fragments-*.kfr'))
        if not images:
            raise ValueError('no recorded image to acknowledge ' + ', '.join(sorted(required)))
        for image in images:
            options = image.with_suffix('.options')
            acknowledged = set(options.read_text().splitlines()) if options.is_file() else set()
            if missing := required - acknowledged:
                raise ValueError(f'{image.name}: recorder did not acknowledge ' + ', '.join(sorted(missing)))
    lanes = checker_lanes(expected / 'bodies.tsv')
    fronts = list(expected.glob('front-*.ksf'))
    if not lanes or len(fronts) != len(lanes):
        raise ValueError(f'expected {len(lanes)} checker inputs, got {len(fronts)}')
    for index, lane in enumerate(lanes if not warm else []):
        front = expected / f'front-{index}.ksf'
        body = receipt / f'bodies-{index}.tsv'
        got = side('--internal-replay-checker', front, front.with_suffix('.ksd'), extra=controls | {
            'KOVA_INTERNAL_CHECKED_BODIES': str(body),
        })
        if got.returncode:
            raise ValueError(got.stderr.decode())
        equal(front.with_suffix('.tsv').read_bytes(), got.stdout)
        equal(lane, body.read_bytes())
    if plan_refused:
        # Core's plan refused the build: its receipt ends at the first gap,
        # and no later seam was reached. The core replay stops at that gap
        # without recording it, so the capture itself is the receipt.
        if b'\ngap\t' not in (expected / 'graphs.tsv').read_bytes():
            raise ValueError('the plan recorded no gap')
        if any(expected.glob('mir-*.ksm')) or any(expected.glob('link-*.ksl')):
            raise ValueError('a refused plan reached a later seam')
    elif not checking:
        warm_args = [expected / name for name in ('warm-0.ksw', 'front-0.ksf', 'front-0.ksd')] if warm else []
        ok(command(side, '--internal-replay-core', expected / 'core-0.ksc', *warm_args,
                   extra=recording(receipt)), 'core replay')
        for leaf in ('graphs.tsv', 'graphs.rows', 'fragments-0.kfr'):
            equal(expected / leaf, receipt / leaf)
        if out_of_line:
            events = (expected / 'graphs.tsv').read_bytes()
            if any(marker not in events for marker in (b'\nresolved\t', b'"whole"', b'"out-of-line"', b'"admitted"')):
                raise ValueError('release resolver did not both admit and refuse variants')
        if budget:
            events = (expected / 'graphs.tsv').read_bytes()
            if any(marker not in events for marker in (b',"admitted",', b',"budget",')):
                raise ValueError('release splices did not both admit and exhaust the growth budget')
        # Missing or mismatched packs fall back to source without a word.
        if pack and b'\npacked\t' not in (expected / 'graphs.tsv').read_bytes():
            raise ValueError('no packed std fragment linked: the installed packs were not used')
        mir = sorted(expected.glob('mir-*.ksm'))
        if not mir:
            raise ValueError('no MIR witness')
        for fixture in mir:
            ok(command(side, '--internal-replay-mir', fixture), fixture.name)
        links = sorted(expected.glob('link-*.ksl'))
        archives = sorted(expected.glob('archive-*.ksl'))
        if archive and not archives:
            raise ValueError('no archive reduction witness')
        for fixture in links:
            rows = expected / f'placement-{fixture.stem.split("-")[1]}.tsv'
            if not rows.exists() or b'\nlayout\t' not in rows.read_bytes():
                raise ValueError(f'no placement rows for {fixture.name}')
            if archive and b'\npull\t' not in rows.read_bytes():
                raise ValueError(f'{rows.name}: the archive walk pulled no member')
        if len(links) == 1 and len(products) == 1:
            for fixture in links + archives:
                exe = receipt / fixture.stem
                ok(command(side, '--internal-replay-link', fixture, exe), fixture.name)
                equal(work / 'plain/product-0', exe)
        elif any((links, archives)) or archive:
            raise ValueError('expected one written product and one link fixture')
        systems = sorted(expected.glob('system-*.ksx'))
        if link_refused and not systems:
            raise ValueError('no system link fixture')
        if systems and (links or len(systems) != 1 or len(products) != (not link_refused)):
            raise ValueError('expected one system link fixture for one product or a refused link')
        for fixture in systems:
            # The object from the recorded request, then the recorded link of it with the
            # recorded objects, through this host's C driver, its result compared.
            out = receipt / fixture.stem
            # Apple's linker signs an executable under its file name: on macOS the
            # replay's is the build's. Only installs that record macOS system links
            # reach this branch on macOS; existing Linux store keys stay valid.
            name = products[0].name if products and sys.platform == 'darwin' else None
            ok(command(side, '--internal-replay-system', fixture, out, *([name] if name else [])), fixture.name)
            equal(fixture.with_suffix('.o'), out / 'kova-code.o')
            if products:
                product = out / 'product' / name if name else out / 'program'
                equal(work / 'plain/product-0', product)
    shutil.rmtree(side.cwd)
    shutil.rmtree(work / 'env')
    print(f'{source.name}: deterministic capture and replay match ({work})')


def verify_warm(stderr, bodies, *, hit_only):
    stats = re.search(rb'package world: exact summaries (\d+) hit (\d+) written, fragments (\d+) hit (\d+) written', stderr)
    if not stats:
        raise ValueError(f'no exact warm world: {stderr!r}')
    hits, writes, f_hits, f_writes = map(int, stats.groups())
    tape = bodies.read_bytes()
    replays = tape.count(b'\treplay\treconstructed\t')
    if not hits or writes or (hit_only and (not f_hits or f_writes or replays)) or (not hit_only and (f_hits or not f_writes or not replays)):
        raise ValueError(f'failed warm control: {stats[0]!r}, reconstructed {replays}')


def tree_digest(root):
    """Content identity of a file or directory: names, types, executable bits, bytes and link targets."""
    h = hashlib.sha256()
    for path in [root, *sorted(root.rglob('*'), key=lambda p: p.relative_to(root).parts)] if root.is_dir() else [root]:
        st = path.lstat()
        name = path.relative_to(root).as_posix().encode()
        if path.is_symlink():
            data = b'link\0' + os.fsencode(os.readlink(path))
        elif path.is_dir():
            data = b'dir'
        elif path.is_file():
            data = b'file\0' + str(st.st_mode & 0o111).encode() + b'\0' + baseline.file_digest(path).encode()
        else:
            raise ValueError(f'unexpected input type: {path}')
        h.update(name + b'\0' + data + b'\n')
    return h.hexdigest()


def install_digest(bin_dir):
    # What a capture runs: the compiler and its runtime support (the archive lane copies exactly these).
    return baseline.digest([tree_digest(bin_dir / 'kova'), tree_digest(bin_dir / 'kova-runtime')])


def main_install(sha):
    """The newest stored ReleaseFast main install of SHA without recorder options. Never build main here."""
    variants = []
    for inputs in (STORE / sha).glob('*/inputs.json'):
        metadata = json.loads(inputs.read_text())
        if (metadata.get('mode') == 'ReleaseFast' and not metadata.get('recorder')
                and (inputs.parent / 'install/bin/kova').is_file()):
            variants.append(inputs.parent)
    if not variants:
        raise ValueError(f'no stored ReleaseFast install of main {sha} in {STORE}; use a main commit '
                         f'that has one (ls -t {STORE}/*/*/install/bin/kova)')
    return max(variants, key=lambda p: p.stat().st_mtime_ns)


def capture_flags(args):
    """The capture flags ARGS sets. A flag left at its default (False or None) is absent, so adding one keeps keys."""
    return {k: v for k, v in vars(args).items() if k not in NOT_FLAGS and v not in (False, None)}


def flag_argv(flags):
    for name, value in sorted(flags.items()):
        if value is True:
            yield '--' + name.replace('_', '-')
        elif value not in (False, None):
            yield f'--{name.replace("_", "-")}={value}'


def stored(args, source, work):
    """Copy the store's capture of SOURCE by main's install into WORK, capturing and publishing it on a miss.

    The key is everything a capture reads: main's commit and tree, the install's bytes and store entry, the input's
    name and bytes, the capture flags that are set, the host toolchain and controls, and CAPTURE_FORMAT, which
    stands for this harness: bump it when a change alters what a capture holds. Branch builds never capture here:
    the only compiler is main's stored install.
    """
    sys.path[:0] = [str(ROOT / 'tools')]
    from shared_host import SHARED_HOST

    if os.environ.get('KOVA_HEAVY_TOKEN') or os.environ.get('KOVA_HEAVY_QUIET'):
        raise ValueError('do not wrap --main in heavy.sh; it queues its own capture')
    os.umask(0o022)
    pins = controls()

    def git(ref):
        return subprocess.check_output(['git', '-C', ROOT, 'rev-parse', '--verify', '--end-of-options', ref],
                                       env=pins, text=True).strip()

    sha = git(f'{args.main}^{{commit}}')
    variant = main_install(sha)
    bin_dir = variant / 'install/bin'
    flags = capture_flags(args)
    zig_cache = str(Path(pwd.getpwuid(os.geteuid()).pw_dir) / '.cache/zig')
    metadata = dict(
        commit=sha, tree=git(f'{sha}^{{tree}}'), install=dict(entry=str(variant), files=install_digest(bin_dir)),
        input=dict(name=source.name, files=tree_digest(source)), flags=flags, controls=pins,
        host=baseline.host_inputs(pins | {'ZIG_GLOBAL_CACHE_DIR': zig_cache}), python=sys.version,
        shared_host=SHARED_HOST, capture_format=CAPTURE_FORMAT)
    # Invalidate only opt-in captures predating the recorder's acknowledgment.
    if flags.keys() & {'all_mir', 'sanitize'}:
        metadata['mir_options_format'] = 1

    def capture(staging, fds):
        # Capture private copies, checked against the key: a concurrent edit or eviction cannot change the receipt.
        shutil.copytree(bin_dir, staging / 'bin', symlinks=True, ignore=lambda d, names:
                        [n for n in names if n not in ('kova', 'kova-runtime')] if Path(d) == bin_dir else [])
        copy = staging / 'source' / source.name
        copy.parent.mkdir()
        (shutil.copytree(source, copy, symlinks=True) if source.is_dir() else shutil.copy2(source, copy))
        if install_digest(staging / 'bin') != metadata['install']['files']:
            raise ValueError(f'main install changed while copying: {bin_dir}')
        if tree_digest(copy) != metadata['input']['files']:
            raise ValueError(f'input changed while copying: {source}')
        result = subprocess.run(queued('test', SHARED_HOST, pins, sys.executable, '-B', __file__, staging / 'bin/kova',
                                       copy, staging / 'capture', *flag_argv(flags), *(f'--lease={fd}' for fd in fds)),
                                pass_fds=fds)
        if result.returncode:
            raise ValueError(f'capture failed (exit {result.returncode}); nothing was stored')
        return staging / 'capture'

    baseline.share(SEAM_STORE, sha, baseline.digest(metadata), metadata, capture, work, 'seam store')
    print(f'{source.name}: stored capture of main {sha[:12]} in {work}')


def arguments():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('paths', type=Path, nargs='+', metavar='[KOVA] SOURCE WORK',
                        help='without --main, the compiler too')
    parser.add_argument('--main', metavar='COMMIT', help="reuse or make the shared capture by main's stored install")
    parser.add_argument('--in-place', action='store_true', help='build a package command at its original path')
    parser.add_argument('--release', action='store_true')
    parser.add_argument('--all-mir', action='store_true', help='record every freshly emitted body, for small inputs')
    parser.add_argument('--sanitize', action='store_true', help='build with kova --sanitize')
    parser.add_argument('--invalid', action='store_true')
    parser.add_argument('--library', action='store_true',
                        help='record an accepted check of a library (no fn main): the checker seam only')
    parser.add_argument('--test', action='store_true', help='record the hosted image of an emitting test command')
    parser.add_argument('--warm', action='store_true', help='use the hosted hit / written miss control')
    parser.add_argument('--archive', action='store_true', help='use an install without the runtime indexes')
    parser.add_argument('--out-of-line', help='require one retained and one out-of-line release variant')
    parser.add_argument('--budget', action='store_true', help='require release splices past the growth budget')
    parser.add_argument('--pack', action='store_true', help='use the installed std packs and require packed fragments')
    parser.add_argument('--link-refused', action='store_true', help='expect the system C link to refuse the build')
    parser.add_argument('--plan-refused', action='store_true', help="expect core's plan to refuse the build at a gap")
    parser.add_argument('--no-prefix', action='store_true',
                        help="produce std's declarations from source, not from the installed image")
    parser.add_argument('--lease', type=int, action='append', default=[], help=argparse.SUPPRESS)
    return parser


def main():
    parser = arguments()
    args = parser.parse_args()
    if len(args.paths) != (2 if args.main else 3):
        parser.error('give KOVA SOURCE WORK, or SOURCE WORK with --main')
    if args.in_place and (args.main or capture_flags(args).keys() != {'in_place'}):
        parser.error('--in-place requires a direct development build without other options')
    if args.test and (args.invalid or args.library or args.warm or args.archive or args.link_refused
                      or args.plan_refused or args.sanitize):
        parser.error('--test requires an accepted hosted test command')
    if args.link_refused and (args.invalid or args.warm):
        parser.error('--link-refused requires a build that reaches the link')
    if args.plan_refused and (args.invalid or args.warm or args.link_refused or args.pack):
        parser.error('--plan-refused requires a build that reaches core planning, and no other expectation')
    if args.library and (args.invalid or args.warm or args.release or args.archive or args.pack or args.link_refused
                         or args.plan_refused or args.out_of_line or args.budget):
        parser.error('--library records a check: only --no-prefix combines with it')
    if args.all_mir and (args.invalid or args.library):
        parser.error('--all-mir requires a build')
    if args.sanitize and (args.invalid or args.library or args.warm or args.pack):
        parser.error('--sanitize requires a build without warm or packed fragments')
    if args.warm and (args.release or args.invalid):
        parser.error('--warm requires a successful development program')
    if args.pack and (args.release or args.invalid):
        parser.error('--pack requires a development build: release and check use no packs')
    if (args.out_of_line or args.budget) and not args.release:
        parser.error('--out-of-line and --budget require --release')
    *compiler, source, work = args.paths
    if work.exists() or work.is_symlink():
        parser.error(f'{work} must be new')
    require_local_links(source)
    if args.main:
        return stored(args, source.resolve(strict=True), work.absolute())
    # A store capture's worker holds the store's locks until it and its commands exit.
    oracle.CAPTURE_FDS = tuple(args.lease)
    run(compiler[0].resolve(), source.resolve(), work.resolve(), args.release, args.invalid, args.warm,
        args.archive, args.out_of_line, args.budget, args.pack, args.link_refused, args.no_prefix, args.plan_refused,
        args.library, all_mir=args.all_mir, sanitize=args.sanitize, test=args.test, in_place=args.in_place)


if __name__ == '__main__':
    try:
        main()
    except (ValueError, OSError, subprocess.SubprocessError) as error:
        sys.exit(f'seam_fixtures: {error}')
