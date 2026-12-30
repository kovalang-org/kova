#!/usr/bin/env python3
"""Measure what native wasm-opt -O3 still saves on browser release builds.
Compare with the stored values only when Clang 21.1.8 built the browser runtime.
"""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

if __name__ == '__main__' and (sys.platform != 'linux' or os.uname().machine != 'x86_64'):
    sys.exit('wasm-gap: the pinned wasm-opt needs x86-64 Linux')

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'bench'))
from build_vs_run import builds  # noqa: E402

# Gzip bytes and percent saved by -O3. A smaller module can still have a wider gap.
GAPS = {'json': (19725, 3.15), 'lru': (9734, 7.34), 'sieve': (6215, 12.97),
        'library': (8907, 7.30), 'kvt': (96742, 2.81), 'playground': (4617642, -1.40)}

# --all-features can introduce imports that WebKit rejects.
FEATURES = ['--enable-' + name for name in ('multivalue', 'simd', 'bulk-memory', 'nontrapping-float-to-int',
                                            'sign-ext', 'mutable-globals')]


def build(kova, name, out):
    if name == 'playground':
        builds.run([sys.executable, '-B', ROOT / 'tools/playground/build.py', out], env=os.environ | {'KOVA': str(kova)})
    else:
        if name == 'kvt':
            package = builds.source('kvt') / 'js'
        elif name == 'library':
            package = ROOT / 'tests/cases/javascript/js_build'
        else:
            package = ROOT / 'bench' / name / 'kova'
        builds.run([kova, 'build', '--release', '--target=browser-wasm', f'--out-dir={out}', package])
    return out / 'app.wasm'


def sizes(path):
    data = path.read_bytes()
    # GZIP=--rsyncable alone can move the gap by more than the limit.
    return (len(data), len(subprocess.check_output(['gzip', '-9n'], input=data, env={'PATH': os.environ['PATH']})),
            len(subprocess.check_output(['brotli', '-q', '11'], input=data)))


def report(name, before, after):
    gap = 100 * (before[1] - after[1]) / before[1]
    size, stored = GAPS[name]
    # Allow 1% in bytes and half a percentage point in savings.
    size_limit, gap_limit = size + size // 100, round(stored + 0.5, 2)
    counts = ' '.join(f'{n:10}' for n in (*before, *after))
    print(f'wasm-gap: {name:10}{counts} {gap:9.2f}% {size:11} {stored:9.2f}%', flush=True)
    if before[1] > size_limit or gap > gap_limit:
        print(f'FAIL {name}: gzip {before[1]} bytes (limit {size_limit}), gap {gap:.6f}% (limit {gap_limit:.2f}%); run '
              f'python3 tools/wasm_gap.py "$KOVA" --only {name}', flush=True)
        return False
    if round(gap, 2) < stored:
        print(f'wasm-gap: lower GAPS[{name!r}][1] in tools/wasm_gap.py from {stored:.2f} to {gap:.2f}', flush=True)
    return True


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova', type=Path)
    parser.add_argument('--only', choices=GAPS)
    args = parser.parse_args()
    kova = args.kova.resolve()
    for tool in ('gzip', 'brotli', 'curl', 'tar'):
        if not shutil.which(tool):
            parser.error(f'install {tool} to run wasm-gap')
    opt = builds.compiler('binaryen') / 'bin/wasm-opt'
    failed = False
    with tempfile.TemporaryDirectory() as tmp:
        print('wasm-gap: program         raw    gzip -9  Brotli 11    -O3 raw    gzip -9  Brotli 11'
              '   gzip gap   stored gz  stored gap', flush=True)
        for name in [args.only] if args.only else GAPS:
            original = build(kova, name, Path(tmp) / name)
            optimized = original.with_name('optimized.wasm')
            subprocess.run([opt, '-O3', *FEATURES, original, '-o', optimized], check=True)
            if not report(name, sizes(original), sizes(optimized)):
                failed = True
    return int(failed)


if __name__ == '__main__':
    sys.exit(main())
