#!/usr/bin/env python3
"""Capture and replay native compiler seams with the original sources absent."""

import argparse
import re
import shutil
from pathlib import Path

from compare import difference
from oracle import Side, pin_times, require_local_links


def equal(left, right):
    delta = difference(left, right)
    if delta:
        raise ValueError(f'{left} != {right}: {delta}')


def checker_lanes(path):
    header, *rows = path.read_bytes().splitlines(keepends=True)
    if header != b'checked-bodies\t2\n':
        raise ValueError(f'{path}: unknown checker receipt')
    lanes = []
    for row in rows:
        tag, lane, rest = row.split(b'\t', 2)
        if tag == b'lane':
            lanes.append(bytearray(header))
        if int(lane) != len(lanes) - 1:
            raise ValueError(f'{path}: bad checker lane order')
        lanes[-1] += tag + b'\t0\t' + rest
    return [bytes(lane) for lane in lanes]


def run(compiler, source, work, release, invalid, warm=False, archive=False, out_of_line=None, budget=False):
    work.mkdir()
    target = source.name
    controls = {'KOVA_INTERNAL_NO_STD_PACK': '1'}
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
    cmd = 'check' if invalid else 'build'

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

    def command(side, *args, extra=None):
        return side(*args, extra=controls | (extra or {}))

    def ok(result, label):
        if result.returncode:
            raise ValueError(f'{label}: {result.returncode}\n{result.stderr.decode(errors="replace")}')

    for name in ('plain', 'one', 'two'):
        receipt = work / name
        receipt.mkdir()
        side = fresh()
        dst = side.cwd / target
        if source.is_dir():
            shutil.copytree(source, dst, symlinks=True)
        else:
            shutil.copy2(source, dst)
        pin_times(dst)
        extra = {} if name == 'plain' else observe(receipt) | {'KOVA_INTERNAL_SEAM_FIXTURES': str(receipt)}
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
            if result.returncode != invalid:
                raise ValueError(f'{source}: {result.returncode}\n{result.stdout!r}\n{result.stderr!r}')
            plain = outcome
            if not invalid:
                products = [Path(line) for line in result.stdout.decode().splitlines()]
                for i, product in enumerate(products):
                    shutil.copy2(side.cwd / product, receipt / f'product-{i}')
        else:
            equal(plain, outcome)
            if not invalid:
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
    if not invalid:
        warm_args = [expected / name for name in ('warm-0.ksw', 'front-0.ksf', 'front-0.ksd')] if warm else []
        ok(command(side, '--internal-replay-core', expected / 'core-0.ksc', *warm_args,
                   extra=observe(receipt) | {'KOVA_INTERNAL_SEAM_FIXTURES': str(receipt)}), 'core replay')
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
        mir = sorted(expected.glob('mir-*.ksm'))
        if not mir:
            raise ValueError('no MIR witness')
        for fixture in mir:
            ok(command(side, '--internal-replay-mir', fixture), fixture.name)
        links = sorted(expected.glob('link-*.ksl'))
        archives = sorted(expected.glob('archive-*.ksl'))
        if archive and not archives:
            raise ValueError('no archive reduction witness')
        if len(links) == 1 and len(products) == 1:
            for fixture in links + archives:
                exe = receipt / fixture.stem
                ok(command(side, '--internal-replay-link', fixture, exe), fixture.name)
                equal(work / 'plain/product-0', exe)
        elif any((links, archives)) or archive:
            raise ValueError('expected one written product and one link fixture')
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


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('compiler', type=Path)
    parser.add_argument('source', type=Path)
    parser.add_argument('work', type=Path)
    parser.add_argument('--release', action='store_true')
    parser.add_argument('--invalid', action='store_true')
    parser.add_argument('--warm', action='store_true', help='use the hosted hit / written miss control')
    parser.add_argument('--archive', action='store_true', help='use an install without the runtime indexes')
    parser.add_argument('--out-of-line', help='require one retained and one out-of-line release variant')
    parser.add_argument('--budget', action='store_true', help='require release splices past the growth budget')
    args = parser.parse_args()
    if args.warm and (args.release or args.invalid):
        parser.error('--warm requires a successful development program')
    if (args.out_of_line or args.budget) and not args.release:
        parser.error('--out-of-line and --budget require --release')
    require_local_links(args.source)
    run(args.compiler.resolve(), args.source.resolve(), args.work.resolve(), args.release, args.invalid, args.warm,
        args.archive, args.out_of_line, args.budget)


if __name__ == '__main__':
    main()
