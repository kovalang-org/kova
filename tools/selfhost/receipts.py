#!/usr/bin/env python3
"""Run the self-hosted compiler's slice receipts on small programs, recorded by the compiler they are compared with.

  receipts.py KOVA PACKAGE OUT SCRATCH [--driver NAME ...] [--build-only]

KOVA is an installed compiler (`bin/kova`) built from this
tree's Zig sources. --builder and --installed-builder change only the compiler building the drivers,
never the recorder. The latter uses the runtime beside the builder instead of bootstrap overrides.
PACKAGE is a copy of compiler/; drivers build into OUT and recordings go under SCRATCH. CC and
CPATH name the C reader archive and header, as for building compiler/. For a Debug compiler
or one built with -Dverify-lowered, set KOVA_SLICE_TRACE_LINES=1 so the native pipeline checks trace lines
under the same policy as KOVA. The fast check sets this for its chosen install.

Every selected driver under PACKAGE/tests with a `receipt.toml` is built (all drivers by default), its programs are recorded by KOVA
(`seam_fixtures.py`, about a tenth of a second each with an optimised compiler), and its receipt runs over them; a
driver exits non-zero when a comparison differs or a row is unmatched. Recording with the compiler that runs here
keeps the receipts in step with the Zig sources: a stored recording would go stale with each change to them or to
std. The receipts run one after another, drivers in name order. --build-only skips fixture preparation and execution.

A driver's `receipt.toml` holds, in its strings, `{root}` (the repository with the recorder's std sources),
`{dir}` (the driver's directory in PACKAGE), `{in}` (a directory of its own for generated programs),
`{bin}` (KOVA's directory), `{python}` (this interpreter) and `{fixtures}` (its recordings, each `{fixtures}/NAME/one`):

  generate = ["{python}", "-B", "{dir}/generate.py", "{in}"]   # optional: writes programs into {in} first
  stack_kib = 128                                              # optional: the receipt's stack limit
  host = "linux-x86_64"                                        # optional: build and run only on this host target
  argv = ["receipt", "{fixtures}/small/one", "{fixtures}/smoke/one/mir-*.ksm"]

  [record]                                                     # NAME = the program and seam_fixtures.py's flags
  small = { source = "{in}/small/branch.kova" }
  "bad_*" = { source = "{in}/bad/*/bad.kova", flags = ["--invalid"] }   # one per match, `*` named as matched

`record = "{in}/record.toml"` instead takes the same table from a file the generate step writes.

Two optional declarations narrow local selection, never the full run:

  via = ["checker.Engine", "mir", "opt"]   # stages reached indirectly by this driver
  generator_reads = ["c_compile"]         # other drivers read by the generator

`via` lists which of parser, checker.Engine, mir and opt the driver runs through other APIs, not which
results it reads from recordings. Direct module imports still count. Include checker.Engine for live
engine use, including type resolution, not for reading checker rows. `generator_reads` promises the
generator and generated recordings have no other inputs under compiler/ outside their own directory
and the named siblings. Omit either key when unsure: its selection defaults to the wider check.

A positional argument with `*` stands for the paths it matches, sorted, and must match one. Options beginning
with `-` are not globbed. Drivers that record the same program with the same flags share one recording.

Migrating a driver from the old list here (a branch that added its receipt to this file's `drivers` and `receipts`,
to test.py's `compiler receipts` route and to tools/gate/README.md's list): move its generate step, recordings and
receipt argv into `compiler/tests/<driver>/receipt.toml` and drop the other three edits. The route already covers
`compiler/src/` and `compiler/tests/`, and the README names no driver.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import nullcontext
import glob
import json
import os
from pathlib import Path
import re
import resource
import subprocess
import sys
import tomllib

from routing import receipt_paths

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
import cread  # noqa: E402
import zig_reference  # noqa: E402
from target_cases import host_target  # noqa: E402

SEAM_FIXTURES = ROOT / 'tools/selfhost/seam_fixtures.py'
JOBS = 4


def memory_jobs(meminfo=Path('/proc/meminfo')):
    """Budget a quarter of available RAM for about 512 MiB per worker."""
    try:
        match = re.search(r'^MemAvailable:\s+(\d+) kB$', meminfo.read_text(), re.M)
    except OSError:
        match = None
    return max(1, min(JOBS, int(match[1]) // (4 * 512 * 1024))) if match else JOBS


def run(argv, label, *, stack=None, env=None, data=None):
    def small_stack():
        resource.setrlimit(resource.RLIMIT_STACK, (stack, resource.getrlimit(resource.RLIMIT_STACK)[1]))

    result = subprocess.run([str(a) for a in argv], capture_output=True, preexec_fn=small_stack if stack else None,
                            env=env, input=data)
    if result.returncode:
        raise Failure(f'{label}: exit {result.returncode}\n' + (result.stdout + result.stderr).decode(errors='replace'))
    return result.stdout.decode(errors='replace')


class Failure(Exception):
    pass


def expand(pattern, label):
    if '*' not in pattern:
        return [pattern]
    matches = sorted(glob.glob(pattern))
    if not matches:
        raise Failure(f'{label}: nothing matches {pattern}')
    return matches


class Driver:
    def __init__(self, declaration, names):
        self.name = declaration.parent.name
        self.spec = tomllib.loads(declaration.read_text())
        unknown = set(self.spec) - {'generate', 'stack_kib', 'host', 'argv', 'record', 'via', 'generator_reads'}
        if unknown or 'argv' not in self.spec:
            raise Failure(f'{declaration}: unknown keys {sorted(unknown)} or no argv')
        self.names = dict(names, dir=declaration.parent, **{'in': names['in'] / self.name},
                          fixtures=names['fixtures'] / self.name)

    def fill(self, text):
        return text.format_map({key: str(value) for key, value in self.names.items()})

    def recordings(self):
        """(name, source, flags) for each program it records, after its generate step."""
        table = self.spec.get('record', {})
        if isinstance(table, str):
            table = tomllib.loads(Path(self.fill(table)).read_text())
        for name, spec in table.items():
            pattern, flags = self.fill(spec['source']), tuple(spec.get('flags', ()))
            if '*' not in name:
                yield name, Path(pattern), flags
                continue
            star = re.compile(re.escape(pattern).replace(r'\*', '([^/]*)'))
            for source in expand(pattern, f'{self.name} {name}'):
                yield name.replace('*', star.fullmatch(source)[1]), Path(source), flags

    def argv(self):
        args = []
        for arg in map(self.fill, self.spec['argv']):
            if arg.startswith('-'):
                args.append(arg)
            else:
                args.extend(expand(arg, f'{self.name} receipt'))
        return args


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('kova', type=Path)
    parser.add_argument('package', type=Path)
    parser.add_argument('out', type=Path)
    parser.add_argument('scratch', type=Path)
    builders = parser.add_mutually_exclusive_group()
    builders.add_argument('--installed-builder', type=Path, help='build drivers with this compiler and its sibling runtime')
    builders.add_argument('--builder', type=Path, help='build drivers with this compiler instead of KOVA')
    parser.add_argument('--completed', type=Path, help='write one name per successful driver execution, or per build with --build-only')
    parser.add_argument('--driver', action='append', help='select this receipt driver (repeatable)')
    parser.add_argument('--queue', action='store_true', help='queue each active worker for a shared candidate slot')
    parser.add_argument('--fit-memory', action='store_true', help='reduce concurrency when memory is scarce')
    parser.add_argument('--build-only', action='store_true', help='build drivers without recording or comparing fixtures')
    args = parser.parse_args()
    # The prefix numbers files in the recorder's std, which can differ from the live tree.
    with (nullcontext(ROOT) if args.build_only else zig_reference.checkout(ROOT)) as root:
        run_receipts(args, root)


def run_receipts(args, root):
    kova, scratch = args.kova.resolve(), args.scratch.resolve()
    names = {'root': root, 'bin': kova.parent, 'python': sys.executable, 'in': scratch / 'in',
             'fixtures': scratch / 'fixtures'}
    declarations = {d.parent.name: d for d in receipt_paths(args.package.resolve())}
    selected = set(args.driver) if args.driver else declarations.keys()
    if missing := selected - declarations.keys():
        raise Failure(f'unknown receipt drivers: {", ".join(sorted(missing))}')
    host = host_target()
    drivers = []
    for name, declaration in declarations.items():
        if name not in selected:
            continue
        driver = Driver(declaration, names)
        required = driver.spec.get('host', host)
        if required != host:
            print(f'{name}: not applicable on {host or "this host"} (requires {required})')
            continue
        drivers.append(driver)

    queue = [ROOT / 'tools/heavy.sh', 'candidate', '--'] if args.queue else []

    builder = args.installed_builder or args.builder or kova
    builder_env = cread.tool_env(os.environ)
    if args.installed_builder:
        builder_env = builder_env.copy()
        for key in ('KOVA_SELFHOST_RUNTIME_BIN', 'KOVA_SELFHOST_RUNTIME_ID', 'KOVA_SELFHOST_STD_PREFIX',
                    'KOVA_SELFHOST_STD_SNAPSHOT', 'KOVA_SELFHOST_STD_SOURCE'):
            builder_env.pop(key, None)

    def build(driver):
        # Each build releases its own slot, even if other drivers are still running.
        run([*queue, builder, 'build', f'--out-dir={args.out / driver.name}', driver.names['dir']],
            f'building {driver.name}', env=builder_env)

    def short_commands(commands):
        # Hundreds of tiny recordings: queue once per busy worker, not once per
        # fixture. The serial comparisons also share one slot, not the whole pool.
        if queue and commands:
            return run([*queue, sys.executable, '-B', __file__, '--worker'], 'receipt worker',
                       data=json.dumps(commands, default=str).encode())
        return run_commands(commands)

    def submit(commands):
        width = min(jobs, len(commands)) if queue else len(commands)
        return [pool.submit(short_commands, commands[i::width]) for i in range(width)]

    jobs = memory_jobs() if args.fit_memory else JOBS
    if args.build_only:
        # Concurrent checks can all see the same free RAM before any driver starts.
        jobs = min(jobs, 2)
    with ThreadPoolExecutor(jobs) as pool:
        shared = {}
        if not args.build_only:
            recorded = scratch / 'recorded'
            recorded.mkdir(parents=True)
            inputs = [([d.fill(a) for a in d.spec['generate']], f'{d.name} inputs', None)
                      for d in drivers if 'generate' in d.spec]
            for future in submit(inputs):
                future.result()
            # Each distinct program and flags once, linked into the fixtures of every driver that declares it.
            for driver in drivers:
                driver.names['fixtures'].mkdir(parents=True)
                for name, source, flags in driver.recordings():
                    key = (source.resolve(), flags)
                    shared.setdefault(key, recorded / str(len(shared)))
                    (driver.names['fixtures'] / name).symlink_to(shared[key])
        recordings = [([sys.executable, '-B', SEAM_FIXTURES, *flags, kova, source, into],
                       f'recording {source} {" ".join(flags)}', None) for (source, flags), into in shared.items()]
        for future in [pool.submit(build, d) for d in drivers] + submit(recordings):
            future.result()

    if args.build_only:
        if args.completed:
            args.completed.write_text(''.join(f'{d.name}\n' for d in drivers))
        return
    comparisons = [([args.out / d.name / d.name, *d.argv()], f'{d.name} receipt', d.spec.get('stack_kib'))
                   for d in drivers]
    print(short_commands(comparisons), end='')
    if args.completed:
        args.completed.write_text(''.join(f'{d.name}\n' for d in drivers))


def run_commands(commands):
    return ''.join(run(argv, label, stack=stack and stack * 1024) for argv, label, stack in commands)


if __name__ == '__main__':
    try:
        if sys.argv[1:] == ['--worker']:
            print(run_commands(json.load(sys.stdin)), end='')
        else:
            main()
    except Failure as failure:
        sys.exit(f'receipts: {failure}')
