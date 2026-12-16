#!/usr/bin/env python3
"""Run the self-hosted compiler's slice receipts on small programs, recorded by the compiler they are compared with.

  receipts.py KOVA PACKAGE OUT SCRATCH

KOVA is an installed compiler (`bin/kova`, its C reader archive in `lib/` and header in `include/`) built from this
tree's Zig sources; PACKAGE is a copy of compiler/; drivers build into OUT and recordings go under SCRATCH. CC and
CPATH name the install's and kstash's archives and headers, as for building compiler/.

Each slice driver under PACKAGE/tests is built, its small programs are recorded by KOVA (`seam_fixtures.py`, about
a tenth of a second each with an optimised compiler), and its receipt runs over them; a driver exits non-zero when a
comparison differs or a row is unmatched. Recording with the compiler that runs here keeps the receipts in step
with the Zig sources: a stored recording would go stale with each change to them or to std.

- body_slice: the deferred-body controls `small` and `reject` (four operators) and `statements` and
  `statements-reject`, from a 128 KiB stack. The 32,768-operator bodies are its README's.
- types_slice: its generated programs (two accepted, one refused per written-type error), not the listed cases.
- mir_slice and alloc_slice: tools/selfhost/seam_smoke.kova, development and release.
- checked_image: the same two recordings' checked images, read into the store and written back byte for byte.
- std_assets: KOVA's installed std assets, and tests/cases/programs/hello recorded with the packs off and on and
  wordfreq with them on.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import resource
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
SEAM_FIXTURES = ROOT / 'tools/selfhost/seam_fixtures.py'
SMOKE = ROOT / 'tools/selfhost/seam_smoke.kova'
STACK = 128 * 1024  # the deep-input entry the slices must run from
JOBS = 4


def run(argv, label, *, stack=None):
    def small_stack():
        resource.setrlimit(resource.RLIMIT_STACK, (stack, resource.getrlimit(resource.RLIMIT_STACK)[1]))

    result = subprocess.run([str(a) for a in argv], capture_output=True, preexec_fn=small_stack if stack else None)
    if result.returncode:
        raise Failure(f'{label}: exit {result.returncode}\n' + (result.stdout + result.stderr).decode(errors='replace'))
    return result.stdout.decode(errors='replace')


class Failure(Exception):
    pass


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kova', type=Path)
    parser.add_argument('package', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('scratch', type=Path)
    args = parser.parse_args()
    kova, tests, scratch = args.kova.resolve(), args.package.resolve() / 'tests', args.scratch.resolve()
    inputs, fixtures = scratch / 'in', scratch / 'fixtures'
    fixtures.mkdir(parents=True)
    run([sys.executable, '-B', tests / 'body_slice/generate.py', inputs / 'body', '--depth', '4'], 'body_slice inputs')
    run([sys.executable, '-B', tests / 'types_slice/generate.py', inputs / 'types'], 'types_slice inputs')

    # (name, source, flags) for each recording.
    body = [('small', inputs / 'body/small/branch.kova', ()),
            ('reject', inputs / 'body/reject/branch.kova', ('--invalid',)),
            ('statements', inputs / 'body/statements/locals.kova', ()),
            ('statements-reject', inputs / 'body/statements-reject/locals.kova', ('--invalid',))]
    types = [(name, inputs / f'types/{name}/{name}.kova', ()) for name in ('types', 'types2')]
    types += [(f'bad_{d.name}', d / 'bad.kova', ('--invalid',)) for d in sorted((inputs / 'types/bad').iterdir())]
    smoke = [('smoke-dev', SMOKE, ()), ('smoke-release', SMOKE, ('--release',))]
    programs = ROOT / 'tests/cases/programs'
    assets = [('hello', programs / 'hello', ()), ('pack-hello', programs / 'hello', ('--pack',)),
              ('pack-wordfreq', programs / 'wordfreq', ('--pack',))]
    drivers = ('body_slice', 'types_slice', 'mir_slice', 'alloc_slice', 'checked_image', 'std_assets')

    def record(name, source, flags):
        run([sys.executable, '-B', SEAM_FIXTURES, *flags, kova, source, fixtures / name], f'recording {name}')

    def build(driver):
        run([kova, 'build', f'--out-dir={args.out / driver}', tests / driver], f'building {driver}')

    with ThreadPoolExecutor(JOBS) as pool:
        for future in [pool.submit(build, d) for d in drivers] + [pool.submit(record, *r) for r in body + types + smoke + assets]:
            future.result()

    def one(names):
        return [fixtures / name / 'one' for name, _, _ in names]

    ksm = sorted(p for d in one(smoke) for p in d.glob('mir-*.ksm'))
    receipts = [
        ('body_slice', ['receipt', *one(body)], STACK),
        ('types_slice', ['receipt', kova.parent / 'kova-runtime/std-prefix.image', *one(types)], None),
        ('mir_slice', ['receipt', *ksm], None),
        ('alloc_slice', ['receipt', *ksm], None),
        ('checked_image', ['receipt', *(d / 'core-0.ksc' for d in one(smoke))], None),
        # No generated std C tables beside an install: their row is the README's.
        ('std_assets', ['receipt', kova.parent, ROOT / 'lib/std', '-',
                        *[('pack:' if flags else '') + str(fixtures / name / 'one') for name, _, flags in assets]], None),
    ]
    for driver, argv, stack in receipts:
        print(run([args.out / driver / driver, *argv], f'{driver} receipt', stack=stack), end='')


if __name__ == '__main__':
    try:
        main()
    except Failure as failure:
        sys.exit(f'receipts: {failure}')
