#!/usr/bin/env python3
"""What it costs to build the Kova compiler itself: v0.1.0's, written in Zig, and v0.3.0's, written in Kova.

    python3 -B bench/build_compare/compiler.py OUT [--side zig|kova] [--zig PATH] [--kova PATH] [--repeats N]

Each side is measured alone and has a receipt of its own, OUT/zig.json and OUT/kova.json. A receipt that is there is
kept, never measured again; OUT/REPORT.md shows those there are. The Kova side builds the source of the commit its
compiler, --kova, was itself built from. README.md, "The compiler itself", says what is compared."""

import argparse
from datetime import datetime
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess as sp
import sys
import tarfile
import time

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
import build_cost
from common import ROOT, capture, cell, table
import kova_at
from swarm import compression, processes_us, usage, warm_zig

ZIG_VERSION = '0.17.1'  # v0.1.0's build.zig.zon
ZIG_COMMIT = '4a37c149686522e5671fa9883149cfcd32652129'  # the tag v0.1.0
KOVA_TAG = 'v0.3.0'  # what the Kova side builds, and with, unless --kova names a compiler
VERSION = {'zig': 'kova 0.1.0', 'kova': 'kova 0.3.0'}  # what each side's compiler, once built, says it is
TITLE = {'zig': 'v0.1.0, in Zig', 'kova': 'v0.3.0, in Kova'}
REPEATS = {'zig': 1, 'kova': 5}
EDITS = 10
LIMIT_S = 3600  # for one build
FREE_GIB = {'zig': 12, 'kova': 4}  # what a side's largest build needs, with room
COMMANDS = {'zig': dict(dev=['zig', 'build', 'compiler'], release=['zig', 'build', 'compiler', '-Doptimize=ReleaseFast']),
            'kova': dict(dev=['kova', 'build', 'cmd/kova'], release=['kova', 'build', '--release', 'cmd/kova'])}
EXE = {'zig': dict(dev='zig-out/bin/kova', release='zig-out/bin/kova'),
       'kova': dict(dev='kova-out/dev/kova', release='kova-out/release/kova')}
# v0.1.0 has no step for the executable alone: its default step also builds the runtime libraries and runs the new
# compiler. This one installs the same executable, with all it is made from, and nothing else.
INSTALL = '    b.installArtifact(kova);\n'
STEP = ('    b.step("compiler", "Install the compiler\'s executable alone")'
        '.dependOn(&b.addInstallArtifact(kova, .{}).step);\n')
# The edited line: in each compiler, the condition in the function that lowers a run of statements to Core, which gains
# a comparison with a number no program reaches. Each edit writes a new number, looked for in the executable's bytes.
NUMBER = 1_513_881_600
EDIT = {'zig': ('src/core/translate.zig', '            if (t.g.current != null) {\n                try t.statement(id, s);',
                '            if (t.g.current != null and statements.len != {n}) {\n                try t.statement(id, s);'),
        'kova': ('src/core/translate.kova', '            if frame.next == frame.run.count {\n',
                 '            if frame.next == frame.run.count || frame.next == {n:_} {\n')}
# What Zig makes once per machine, whatever the program, that v0.1.0's build uses and the small program in pure Zig
# doesn't ask for: its reader of C headers, the compiler runtime in the forms for a program with the C library, for a
# stripped one and for a shared library, and the stubs of the glibc that library names.
WARM_ZIG_C = {'build.zig': '''\
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const main = b.createModule(.{
        .root_source_file = b.path("main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    main.addImport("c", b.addTranslateC(.{
        .root_source_file = b.path("c.h"),
        .target = target,
        .optimize = optimize,
    }).createModule());
    b.installArtifact(b.addExecutable(.{ .name = "warm", .root_module = main }));
    const host = b.createModule(.{ .root_source_file = b.path("host.zig"), .target = b.graph.host, .strip = true });
    b.installArtifact(b.addExecutable(.{ .name = "warm-host", .root_module = host }));
    const shared = b.createModule(.{
        .target = b.resolveTargetQuery(.{
            .cpu_arch = .x86_64,
            .os_tag = .linux,
            .abi = .gnu,
            .cpu_model = .baseline,
            .glibc_version = .{ .major = 2, .minor = 34, .patch = 0 },
        }),
        .optimize = .fast,
        .link_libc = true,
        .pic = true,
        .strip = true,
    });
    shared.addCSourceFile(.{ .file = b.path("shared.c") });
    shared.linkSystemLibrary("m", .{ .use_pkg_config = .no, .needed = true });
    b.installArtifact(b.addLibrary(.{ .name = "warm-shared", .root_module = shared, .linkage = .dynamic }));
}
''', 'c.h': 'int abs(int);\n', 'shared.c': 'int warm(void) { return 0; }\n',
              'main.zig': 'const c = @import("c");\n\npub fn main() void {\n    _ = c.abs(-1);\n}\n',
              'host.zig': 'pub fn main() void {}\n'}
WARM_KOVA = ('import std\nimport std::stdout\n\n'
             'fn main(io: std::Io) !std::IoError {\n    try stdout::print("ready\\n", io)\n}\n')
METRICS = (('Wall, s', 'wall_ns', 1e9), ('CPU, s', 'cpu_us', 1e6), ('Peak memory, MiB', 'peak_kib', 1024),
           ('Largest process, MiB', 'max_rss_kib', 1024))


def dump(path, data):
    path.write_text(json.dumps(data, indent=2) + '\n')


def text_lines(paths):
    """Lines of the files, split into tests (a `*.test.*` file, a top-level `test` block) and the rest: all of them,
    and those with code (neither blank nor a comment alone)."""
    out = dict(files=0, lines=0, code=0, test_lines=0, test_code=0)
    for path in paths:
        out['files'] += 1
        whole, block = '.test.' in path.name, False
        for line in path.read_text(errors='replace').splitlines():
            block = block or bool(re.match(r'test\b.*\{$', line))
            kind = 'test_' if whole or block else ''
            out[kind + 'lines'] += 1
            out[kind + 'code'] += bool(line.strip()) and not line.lstrip().startswith('//')
            block = block and line != '}'
    return out


def line_counts(side, src):
    def under(root, *suffixes):
        return sorted(p for p in (src / root).rglob('*') if p.is_file() and p.suffix in suffixes)
    if side == 'zig':
        return {'compiler (src/**/*.zig)': text_lines(under('src', '.zig')),
                'build script (build.zig)': text_lines([src / 'build.zig']),
                'vendored, compiled by this build (vendor/aro/**/*.zig)': text_lines(under('vendor/aro', '.zig'))}
    return {'compiler (src/, cmd/kova: *.kova)': text_lines(under('src', '.kova') + under('cmd/kova', '.kova')),
            'compiler (src/: *.c, *.h)': text_lines(under('src', '.c', '.h'))}


def files(root):
    return {str(p.relative_to(root)): p.stat().st_size for p in sorted(root.rglob('*')) if p.is_file()}


def memory_kib(field):
    return int(re.search(rf'^{field}: +(\d+) kB$', Path('/proc/meminfo').read_text(), re.M)[1])


def machine(out):
    cpu = next((line.partition(':')[2].strip() for line in Path('/proc/cpuinfo').read_text().splitlines()
                if line.startswith('model name')), platform.processor())
    system = platform.freedesktop_os_release().get('PRETTY_NAME')
    policy = Path('/sys/devices/system/cpu/cpu0/cpufreq')
    return dict(cpu=cpu, cpus=os.cpu_count(), memory_kib=memory_kib('MemTotal'),
                cpu_policy={name: p.read_text().strip() for name in
                            ('scaling_driver', 'scaling_governor', 'energy_performance_preference', 'scaling_max_freq')
                            if (p := policy / name).is_file()},
                system=system, kernel=platform.release(),
                filesystem=capture('findmnt', '-n', '-o', 'FSTYPE', '-T', str(out)), compression=compression(out))


class Side:
    def __init__(self, side, args):
        self.expected = VERSION[side]
        self.side, self.out = side, args.out / side
        if self.out.exists():
            raise SystemExit(f'{self.out} is left from a run that failed: read its logs, then remove it')
        free = memory_kib('MemAvailable') / 2**20
        if free < FREE_GIB[side]:
            raise SystemExit(f'{free:.1f} GiB of memory is free; the {side} side needs {FREE_GIB[side]}')
        self.out.mkdir()
        self.env = dict(PATH=os.environ['PATH'], LC_ALL='C')
        if side == 'zig':
            tool = Path(shutil.which(args.zig) or args.zig).resolve()
            self.env['PATH'] = f'{tool.parent}:{self.env["PATH"]}'
            found = sp.run([tool, 'version'], cwd=self.out, capture_output=True, text=True)
            if found.stdout.strip() != ZIG_VERSION or not (tool.parent / 'lib/std').is_dir():
                raise SystemExit(f'{tool} is not an unpacked Zig {ZIG_VERSION}, which v0.1.0 pins; give one with --zig')
            self.commit, self.tools = ZIG_COMMIT, dict(zig=ZIG_VERSION)
        else:
            prefix = args.kova.resolve().parents[1] if args.kova else kova_at.install(kova_at.resolve(KOVA_TAG))
            tool, stamp = prefix / 'bin/kova', prefix / 'REVISION'
            self.commit = stamp.read_text().partition('\n')[0] if stamp.is_file() else ''
            if not kova_at.complete(prefix, self.commit):
                raise SystemExit(f'{tool} is not a commit\'s released form: tools/kova_at.py --release-exact makes it')
            found = sp.check_output([tool, 'version'], cwd=self.out, text=True).partition(' (commit')[0]
            # The release candidate predates the version bump. Check its exact source and version.
            if self.commit == '2b89aba2dca52657f1e4dfb6af0b45cd2e30b241':
                self.expected = 'kova 0.2.0'
            if found != self.expected:
                raise SystemExit(f'{tool} is {found}, not {self.expected}')
            self.tools = dict(kova=f'{self.commit[:9]}, release',
                              **{name: capture(name, '--version').splitlines()[0] for name in ('cc', 'ld.lld')})
        self.tool = tool
        self.archive = self.out / 'source.tar'
        sp.run(['git', '-C', ROOT, 'archive', '-o', self.archive, self.commit], check=True)
        self.home = self.warm()
        self.built = []

    def place(self, root, home=None):
        """Fresh source, home (with the warmed cache) and temporary directory under root."""
        (root / 'tmp').mkdir(parents=True)
        if home:
            shutil.copytree(home, root / 'home', symlinks=True)
        else:
            (root / 'home').mkdir()
        with tarfile.open(self.archive) as tar:
            tar.extractall(root / 'src', filter='data')
        if self.side == 'zig':
            script = root / 'src/build.zig'
            self.replace(script, INSTALL, INSTALL + STEP)
        return root / 'src'

    def environment(self, root):
        env = dict(self.env, HOME=str(root / 'home'), TMPDIR=str(root / 'tmp'))
        if self.side == 'kova':  # the compiler's documented build: tools/gate/README.md, "Direct compiler build"
            env['CC'] = f'cc -fuse-ld=lld -L{root}/src/vendor/cread/linux-x86_64'
        return env

    def warm(self):
        """The tool as installed and used before, by one small program in both modes: a home to copy."""
        root = self.out / 'warm'
        (root / 'home').mkdir(parents=True)
        (root / 'tmp').mkdir()
        env = dict(self.env, HOME=str(root / 'home'), TMPDIR=str(root / 'tmp'))
        start = time.monotonic()
        if self.side == 'zig':
            warm_zig(root, env)
            project = root / 'c'
            project.mkdir()
            for name, text in WARM_ZIG_C.items():
                (project / name).write_text(text)
            for flags in ([], ['-Doptimize=ReleaseFast']):
                sp.run([self.tool, 'build', *flags], cwd=project, env=env, check=True)
        else:
            project = root / 'project'
            (project / 'src').mkdir(parents=True)
            (project / 'kova.toml').write_text('name = "warm"\nversion = "0.1.0"\n')
            (project / 'src/main.kova').write_text(WARM_KOVA)
            for flags in ([], ['--release']):
                sp.run([self.tool, 'build', *flags, '.'], cwd=project, env=env, check=True, stdout=sp.DEVNULL)
        self.warmed = dict(wall_s=time.monotonic() - start, cache=usage(root / 'home')['tool'])
        return root / 'home'

    @staticmethod
    def replace(path, old, new):
        text = path.read_text()
        if text.count(old) != 1:
            raise SystemExit(f'{path}: expected one place to edit, found {text.count(old)}')
        path.write_text(text.replace(old, new))

    def edit(self, src, i):
        name, old, new = EDIT[self.side]
        before = new.replace('{n:_}', f'{NUMBER + i - 1:_}').replace('{n}', str(NUMBER + i - 1)) if i > 1 else old
        after = new.replace('{n:_}', f'{NUMBER + i:_}').replace('{n}', str(NUMBER + i))
        self.replace(src / name, before, after)

    def disk(self, root, exe, tracked):
        """Bytes allocated: the executable, and all else the builds left (build directories, caches, temporary files),
        less the warmed cache each run starts with."""
        product = exe.stat().st_blocks * 512
        return dict(product=product, caches=usage(root, tracked)['tool']['blocks'] - product
                    - self.warmed['cache']['blocks'])

    def build(self, root, tier, label, number=None):
        """One timed build in a control group of its own."""
        src = root / 'src'
        exe = src / EXE[self.side][tier]
        old = exe.read_bytes() if number else b''
        raw = root.with_name(f'{root.name}-{label}')
        raw.mkdir()
        plan = dict(steps=[dict(argv=[str(self.tool), *COMMANDS[self.side][tier][1:]])], cwd=str(src),
                    env=self.environment(root), exe=str(exe))
        os.sync()
        load, others = os.getloadavg()[0], processes_us()
        result = build_cost.scope([sys.executable, '-B', __file__], raw, [plan], False, LIMIT_S)
        others = processes_us() - others
        if 'error' in result:
            raise SystemExit(result['error'])
        if number:
            code = number.to_bytes(4, 'little')
            if exe.read_bytes().count(code) <= old.count(code):
                raise SystemExit(f'{label}: the edit did not reach the generated code of {exe}')
        sample = {key: result[key] for _, key, _ in METRICS}
        sample.update(user_us=result['user_us'], sys_us=result['sys_us'], load_before=load,
                      group_cpu_us=result['group_cpu_us'], swap_peak_kib=result['swap_peak_kib'],
                      other_cpu_us=max(0, others - result['group_cpu_us']))
        self.built.append(dict(run=root.name, label=label, **sample))
        dump(self.out / 'built.json', self.built)  # what a run that fails later had measured
        print(f'{self.side} {label}: {sample["wall_ns"] / 1e9:.2f} s wall, {sample["cpu_us"] / 1e6:.2f} s CPU, '
              f'{sample["peak_kib"] / 1024:,.0f} MiB', flush=True)
        return sample

    def check(self, root, tier):
        """The new compiler starts, and is the version its side is about."""
        exe, env = root / 'src' / EXE[self.side][tier], self.environment(root)
        if self.side == 'kova':  # built alone, it is told where the standard library is
            env.update(KOVA_SELFHOST_STD_PREFIX=str(self.tool.parent / 'kova-runtime/std-prefix.image'),
                       KOVA_SELFHOST_STD_SOURCE=str(root / 'src/lib/std'))
        found = sp.check_output([exe, 'version'], cwd=root, env=env, text=True).splitlines()[0]
        if found != self.expected:
            raise SystemExit(f'{exe} is {found}, not {self.expected}')
        return found

    def repeat(self, n):
        out = {}
        for tier in ('dev', 'release'):
            root = self.out / f'{n}-{tier}'
            src = self.place(root, self.home)
            tracked = {str(p.relative_to(root)) for p in src.rglob('*') if not p.is_dir()}
            exe = src / EXE[self.side][tier]
            prepared = files(root / 'home')
            sample = self.build(root, tier, 'cold')
            added = {name: size for name, size in files(root / 'home').items() if name not in prepared}
            if once := [name for name in added if name.startswith('.cache/zig/o/')]:
                raise SystemExit(f'{root.name}: the preparation left out what Zig builds once per machine: {once}')
            out[tier] = dict(sample, cache_added=added,
                             disk=self.disk(root, exe, tracked), version=self.check(root, tier))
            if tier == 'dev':
                out['edits'] = []
                for i in range(1, EDITS + 1):
                    self.edit(src, i)
                    sample = self.build(root, tier, f'edit{i}', NUMBER + i)
                    out['edits'].append(dict(sample, disk=self.disk(root, exe, tracked)))
                self.check(root, tier)
            shutil.rmtree(root)
        return out

    def run(self, repeats):
        started, begin = datetime.now().astimezone().isoformat(timespec='seconds'), time.monotonic()
        host = machine(self.out)
        pristine = self.out / 'pristine'
        lines = line_counts(self.side, self.place(pristine))
        shutil.rmtree(pristine)
        samples = [self.repeat(n) for n in range(repeats)]
        name, old, new = EDIT[self.side]
        return dict(side=self.side, compiler=TITLE[self.side], commit=self.commit, repeats=repeats,
                    started=started, duration_s=time.monotonic() - begin, machine=host, tools=self.tools,
                    commands={tier: ' '.join(argv) for tier, argv in COMMANDS[self.side].items()},
                    environment=self.environment(Path('<run>')) | dict(PATH='<PATH>'),
                    added_step=STEP.strip() if self.side == 'zig' else None,
                    edit=dict(file=name, old=old, new=new, first_number=NUMBER + 1, count=EDITS),
                    lines=lines, warm=self.warmed, samples=samples)


def readings(receipt):
    """Each reading's values, one per repeat."""
    samples = receipt['samples']
    rows = {}
    for name, picked in (('Cold development build', [s['dev'] for s in samples]),
                         ('Cold release build', [s['release'] for s in samples]),
                         ('Development rebuild after one edit', [s['edits'][0] for s in samples])):
        for label, key, unit in METRICS:
            rows[name, label] = [p[key] / unit for p in picked]
    ten = 'Ten edits in a row, a rebuild after each'
    for label, key, unit in METRICS:
        total = sum if key in ('wall_ns', 'cpu_us') else max
        rows[ten, label] = [total(e[key] for e in s['edits']) / unit for s in samples]
    for state, pick in (('after the cold development build', lambda s: s['dev']),
                        ('after the ten edits', lambda s: s['edits'][-1]),
                        ('after the cold release build', lambda s: s['release'])):
        for part, words in (('product', 'executable'), ('caches', 'caches and build directories')):
            rows[f'Disk {state}', f'{words}, MiB'] = [pick(s)['disk'][part] / 2**20 for s in samples]
    return rows


def report(receipts):
    # Rounded: the memory the kernel leaves to use differs a little from one kernel to the next.
    if len({(r['machine']['cpu'], r['machine']['cpus'], round(r['machine']['memory_kib'] / 2**20))
            for r in receipts}) > 1:
        raise SystemExit('the receipts are from different machines: not comparable')
    many = {r['side']: 'single reading' if r['repeats'] == 1 else f'median [lowest, highest] of {r["repeats"]}'
            for r in receipts}
    rows = [readings(r) for r in receipts]

    def show(values):
        return cell(values) if len(values) > 1 else f'{values[0]:,.3f}'
    lines = ['# Building the Kova compiler',
             'Only the compiler\'s executable is built. What is in and out of each side: '
             '`bench/build_compare/README.md`, "The compiler itself". Peak memory is the build\'s control group: every '
             'process and the page cache charged to it.',
             table(','.join(['Reading', 'Measure', *(f'{r["compiler"]} ({many[r["side"]]})'.replace(',', '')
                                                     for r in receipts)]),
                   [(*key, *(show(r[key]) for r in rows)) for key in rows[0]])]
    for r in receipts:
        host, builds = r['machine'], [b for s in r['samples'] for b in (s['dev'], s['release'], *s['edits'])]
        busy = max(b['other_cpu_us'] * 1e3 / (b['wall_ns'] * host['cpus']) for b in builds)
        swaps = [b['swap_peak_kib'] for b in builds]
        swapped = 'not counted by this kernel' if None in swaps else f'{max(swaps) / 1024:,.0f} MiB'
        added = [s[tier]['cache_added'] for s in r['samples'] for tier in ('dev', 'release')]
        lines += [f'## {r["compiler"]}',
                  f'Commit `{r["commit"][:9]}`; {many[r["side"]]}; started {r["started"]}, {r["duration_s"] / 60:.0f} '
                  f'minutes. {", ".join(f"{k}: {v}" for k, v in r["tools"].items())}. {host["cpu"]}, {host["cpus"]} '
                  f'logical CPUs, {host["memory_kib"] / 2**20:.1f} GiB; {host["system"]}, Linux {host["kernel"]}; '
                  f'{host["filesystem"]} (compression {host["compression"]}). Other processes used at most '
                  f'{busy:.1%} of the machine\'s CPU time during a build. Most of a build swapped out, which peak '
                  f'memory leaves out: {swapped}. Cold: `{r["commands"]["dev"]}`, '
                  f'`{r["commands"]["release"]}`. Edited: `{r["edit"]["file"]}`. Preparing the '
                  f'tool, by small programs built in both modes before the clock starts, took '
                  f'{r["warm"]["wall_s"]:.1f} s and left '
                  f'{r["warm"]["cache"]["blocks"] / 2**20:.1f} MiB in the tool\'s cache. A cold build added to that '
                  f'cache, beside its own build directory, at most {max(map(len, added))} files, '
                  f'{max(sum(a.values()) for a in added) / 1024:,.1f} KiB.',
                  table('Source,Files,Lines,Lines of code,Test lines,Test lines of code',
                        [(name, *(f'{n[k]:,}' for k in ('files', 'lines', 'code', 'test_lines', 'test_code')))
                         for name, n in r['lines'].items()])]
    return '\n\n'.join(lines) + '\n'


def main():
    if len(sys.argv) > 2 and sys.argv[1] == '_build_scope':
        return build_cost.worker(Path(sys.argv[2]))
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument('out', type=lambda s: Path(s).resolve(), help='directory for receipts, on a disk-backed filesystem')
    p.add_argument('--side', choices=REPEATS, help='measure this side alone (default: both, Zig first)')
    p.add_argument('--zig', default='zig', help=f'the zig of an unpacked Zig {ZIG_VERSION} (default: the PATH\'s)')
    p.add_argument('--kova', type=Path, help='bin/kova of an install by tools/kova_at.py, '
                   f'whose commit is the source built (default: the tag {KOVA_TAG}\'s, made or found by it)')
    p.add_argument('--repeats', type=int, help='instead of once for Zig, five times for Kova')
    args = p.parse_args()
    if (platform.system(), platform.machine()) != ('Linux', 'x86_64'):
        p.error('needs x86-64 Linux')
    if args.repeats is not None and args.repeats < 1:
        p.error('--repeats: at least 1')
    args.out.mkdir(parents=True, exist_ok=True)
    if capture('findmnt', '-n', '-o', 'FSTYPE', '-T', str(args.out)) in ('tmpfs', 'ramfs'):
        p.error(f'{args.out} is in memory; the builds\' files would count as memory')
    if len(os.sched_getaffinity(0)) != os.cpu_count():
        p.error('needs every CPU of the machine')
    for side in (args.side,) if args.side else REPEATS:
        receipt = args.out / f'{side}.json'
        if receipt.exists():
            print(f'{receipt}: kept, not measured again')
            continue
        dump(receipt, Side(side, args).run(args.repeats or REPEATS[side]))
        shutil.rmtree(args.out / side)
    receipts = [json.loads(f.read_text()) for side in REPEATS if (f := args.out / f'{side}.json').exists()]
    (args.out / 'REPORT.md').write_text(report(receipts))
    print(args.out / 'REPORT.md')


if __name__ == '__main__':
    main()
