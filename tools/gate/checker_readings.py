"""Native release compiler, cold compiler check and development build, old/new/new/old.

Run at the source root: python3 tools/gate/checker_readings.py OUT --builder KOVA
An explicit --kova must already be an installed native release compiler.
"""

from collections import defaultdict
import filecmp
import hashlib
import os
import statistics
import subprocess
import sys

from checker_compare import compiler, compiler_env, options, queued


def sample(out, kova, target, mode, index):
    row = out / f'{target}-{index}-{mode}'
    command = ['check', 'compiler'] if target == 'check' else ['build', '--out-dir=product', 'compiler/cmd/kova']
    product = out / 'product/kova'
    product.unlink(missing_ok=True)
    perf = ['perf', 'stat', '-x,', '-o', row.with_suffix('.stat'), '-e', 'instructions:u,cycles:u']
    timer = ['/usr/bin/time', '-f', '%U %S %M', '-o', row.with_suffix('.time')]
    with row.with_suffix('.log').open('wb') as log:
        subprocess.run([*perf, *timer, kova, *command], cwd=out, stdout=log, stderr=subprocess.STDOUT,
                       env=dict(os.environ, KOVA_CHECKER=mode), check=True)
    counts = {}
    for line in row.with_suffix('.stat').read_text().splitlines():
        if line and not line.startswith('#'):
            count, _, event, _, percent, *_ = line.split(',')
            if float(percent) != 100:
                raise ValueError(f'multiplexed: {row} {line}')
            counts[event] = int(count)
    user, system, rss = row.with_suffix('.time').read_text().split()
    output = product if target == 'build' else row.with_suffix('.log')
    with output.open('rb') as stream:
        digest = hashlib.file_digest(stream, 'sha256').hexdigest()
    return [counts['instructions:u'], counts['cycles:u'], round(float(user) + float(system), 2), int(rss)], digest


def measure(out, kova):
    os.environ.update(KOVA_CACHE='0', LC_ALL='C', **compiler_env())
    os.environ.pop('KOVA_CHECKER_DIFF', None)
    # The first link can build the installed std C support. Keep that one-off
    # work out of the first old row; Kova artifacts and the body store stay off.
    with (out / 'prepare.log').open('wb') as log:
        subprocess.run([kova, 'build', '--out-dir=product', 'compiler/cmd/kova'], cwd=out,
                       stdout=log, stderr=subprocess.STDOUT, env=dict(os.environ, KOVA_CHECKER='old'), check=True)
    subprocess.run(['uptime'], check=True)
    with (out / 'readings.tsv').open('x') as table:
        def emit(*fields):
            print(*fields, sep='\t', file=table, flush=True)
            print(*fields, flush=True)

        emit('target', 'mode', 'instructions:u', 'cycles:u', 'cpu_s', 'peak_KiB', 'sha256')
        # A check diagnostic difference must not hide a build failure. Compare
        # products outside perf, retaining the first old binary across unlink.
        differences = set()
        reference = out / 'old-kova'
        for target in ('check', 'build'):
            rows = defaultdict(list)
            outputs = set()
            for index, mode in enumerate(('old', 'new', 'new', 'old')):
                values, digest = sample(out, kova, target, mode, index)
                emit(target, mode, *values, digest)
                rows[mode].append(values)
                outputs.add(digest)
                if target == 'build':
                    product = out / 'product/kova'
                    if index == 0:
                        reference.hardlink_to(product)
                    elif not filecmp.cmp(reference, product, shallow=False):
                        differences.add(target)
            for mode, samples in rows.items():
                emit(target, mode + '-mean', *(round(statistics.mean(c), 3) for c in zip(*samples)), '-')
            if len(outputs) != 1:
                differences.add(target)
        if differences:
            raise ValueError(f'{", ".join(sorted(differences))}: different outputs')


def main():
    parser = options(__doc__)
    parser.add_argument('--worker', action='store_true', help='run inside a timing allocation')
    args = parser.parse_args()
    args.out = args.out.resolve()
    if args.worker:
        measure(args.out, args.kova)
    else:
        kova = compiler(args, release=True)
        queued('measure', sys.executable, '-B', __file__, args.out, '--worker', '--kova', kova)


if __name__ == '__main__':
    main()
