#!/usr/bin/env python3
"""Check every selected matrix row, then run accepted shapes in native test packs.

See README.md for the recipes, coverage format, and host gate commands.
"""

import argparse
import os
from pathlib import Path
import re
import shutil
import signal
import sqlite3
import sys

sys.dont_write_bytecode = True

from driver import KOVA, MAX_SECONDS, Stop
from packs import MODES
import packed
import slices


def materialize(probes, work, stopped):
    """A program directory per hand probe `.kova` file (a directory probe is copied whole)."""
    if os.path.isdir(work):
        shutil.rmtree(work)
    os.makedirs(work)
    for name in sorted(os.listdir(probes)):
        slices.checkpoint(stopped)
        src = os.path.join(probes, name)
        if name.endswith(".kova"):
            pid = name[: -len(".kova")]
            d = os.path.join(work, pid)
            os.makedirs(d)
            text = Path(src).read_text()
            first = text.split("\n", 1)[0]
            m = re.match(r"//\s*expect:\s*((?:accept|reject|either|panic)(?:\[[a-z0-9,|-]+\])?)\s*(.*)", first)
            if not m:
                sys.exit(f"{src}: first line is not `// expect: accept|reject|either|panic …`")
            shutil.copy(src, os.path.join(d, "p.test.kova"))
            with open(os.path.join(d, "expect"), "w") as f:
                f.write(f"{m.group(1)} {m.group(2)}\nprobe={pid}\n")
        elif os.path.isdir(src) and os.path.exists(os.path.join(src, "expect")):
            shutil.copytree(src, os.path.join(work, name))
    return work


def merge(argv):
    ap = argparse.ArgumentParser(description='Merge receipts and verify every row is covered')
    ap.add_argument('receipts', type=Path)
    directory = ap.parse_args(argv).receipts
    return packed.merge(slices.load(directory / 'plan.json'), directory)


def run(argv):
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument('dir', type=Path)
    ap.add_argument('-j', type=int, default=3)
    ap.add_argument('--kova', type=Path, default=KOVA)
    ap.add_argument('--backend', choices=('sanitized-runtime', 'checked-heap'),
                    help='run just this recipe for diagnosis (default: all required modes)')
    ap.add_argument('--sanitizer', choices=('address', 'thread'))
    ap.add_argument('--timeout', type=int, default=120, help='seconds for each verdict check or native test child')
    ap.add_argument('--work', type=Path, help='probes: materialize DIR here first')
    ap.add_argument('--only', default='', help='include IDs containing this string')
    ap.add_argument('--receipts', type=Path, help='checkpoint directory (default: DIR/.receipts)')
    ap.add_argument('--slice', type=lambda v: v if v == 'next' else int(v), default='next',
                    help='zero-based slice index, or next: check all rows before packing (default)')
    ap.add_argument('--slice-size', type=int, default=1000)
    ap.add_argument('--verify-lowered', action='store_true', help='verify lowered code in every native test')
    ap.add_argument('--verdict-only', action='store_true', help='check rows without starting the execution pass')
    ap.add_argument('--pack-size', type=int, default=24, help='maximum tests per packed package')
    ap.add_argument('--seconds', type=float, default=MAX_SECONDS, help='wall budget for an invocation (max 570)')
    args = ap.parse_args(argv)
    if min(args.j, args.timeout, args.slice_size, args.pack_size) < 1 or not 0 < args.seconds <= MAX_SECONDS:
        ap.error('jobs, timeout, slice size, pack size and seconds must be positive; seconds must be at most 570')
    if args.sanitizer and args.backend != 'sanitized-runtime':
        ap.error('--sanitizer requires --backend sanitized-runtime')
    stop = Stop(args.seconds)
    for sig in (signal.SIGINT, signal.SIGTERM):
        signal.signal(sig, lambda *_: stop.event.set())
    root = args.dir.resolve(strict=True)
    if args.work is not None:
        work_dir = args.work.resolve()
        if work_dir == root or work_dir in root.parents or root in work_dir.parents:
            ap.error('--work must be separate from the probe directory')
        if args.receipts and args.receipts.resolve().is_relative_to(work_dir):
            ap.error('--receipts must be outside --work')
        root = Path(materialize(root, work_dir, stop.requested))
    directory = args.receipts.resolve() if args.receipts else root / '.receipts'
    rows = sorted(p.name for p in root.iterdir() if args.only in p.name and (p / 'expect').is_file())
    if not rows:
        ap.error('no matching rows')
    if any(directory.is_relative_to(root / r) for r in rows):
        ap.error('--receipts must be outside row directories')
    kova = args.kova.resolve(strict=True)
    mode = {'checked-heap': 'heap', 'sanitized-runtime': args.sanitizer or 'address'}.get(args.backend)
    env = os.environ.copy()
    # UBSan commonly recovers by default; a driver may not show a passing child's stderr.
    env.update(UBSAN_OPTIONS='halt_on_error=1', ASAN_OPTIONS='halt_on_error=1:detect_leaks=1',
               LSAN_OPTIONS='exitcode=23', TSAN_OPTIONS='halt_on_error=1:exitcode=66')
    plan = slices.make_plan(root, rows, args.slice_size, kova, args.timeout, env, stop.requested)
    plan.update(pack_size=args.pack_size, mode=mode, pack=args.work is None, verify_lowered=args.verify_lowered)
    selected = rows if args.slice == 'next' else slices.shard_rows(plan, args.slice)
    if not selected:
        ap.error(f'--slice must be next or in 0..{(len(rows) - 1) // args.slice_size}')
    slices.require_plan(directory, plan)
    if not args.verdict_only:
        print('recipes: ' + '; '.join('kova test ' + ' '.join(MODES[m]) for m in ([mode] if mode else MODES)), flush=True)
    status = packed.work(root, selected, directory, kova, env, stop, plan, args.j, args.verdict_only)
    if status == 75:
        print(f'{directory}: incomplete; rerun the same command to resume', flush=True)
        return status
    if args.verdict_only:
        return status
    if args.receipts is None and args.slice == 'next':
        return packed.merge(plan, directory, root)
    print(f'{directory}: requested rows complete; `run.py merge {directory}` gives the verdict', flush=True)
    return 0


def main():
    argv = sys.argv[1:]
    try:
        return merge(argv[1:]) if argv[:1] == ['merge'] else run(argv)
    except slices.Stopped:
        print('matrix: stopped during slice preparation; rerun the same command to resume', flush=True)
        return 75
    except (OSError, ValueError, sqlite3.Error) as exc:
        print(f'matrix: {exc}', file=sys.stderr)
        return 2


if __name__ == '__main__':
    raise SystemExit(main())
