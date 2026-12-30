#!/usr/bin/env python3
"""Run independent native regression probes on Linux."""

import argparse
import hashlib
from collections import Counter, deque
from contextlib import suppress
from dataclasses import dataclass
import os
import platform
from pathlib import Path
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'tools'))
from no_core_dumps import no_core_dumps  # noqa: E402
from target_cases import no_macos_archives  # noqa: E402


@dataclass(frozen=True)
class Probe:
    script: Path
    needs: tuple
    serial: bool
    opt_in: str | None
    variant: str = ''
    fast: bool = True
    only: tuple = ()  # (kind, why) of each `# linux-only` or `# x86-64-only` line that covers it; (): runs anywhere
    links: tuple = ()  # systems whose link archives a remote build must supply
    tools: tuple = ()  # mandatory inputs, unlike skippable # needs
    out_of_line: tuple = ()  # `# out-of-line:` names: functions no call splices (KOVA_INTERNAL_OUT_OF_LINE)

    @property
    def name(self):
        family = self.script.parent.name
        return f'{family}-{self.variant}' if self.variant else family

    @classmethod
    def read(cls, script):
        needs = []
        serial = False
        opt_in = None
        variants = []
        tier = None
        fast = []
        scoped = []  # (kind, its variants or None for every one, value)
        out_of_line = []
        with script.open() as source:
            for line in source:
                line = line.strip()
                if line.startswith('# needs:'):
                    needs.extend(line.split(':', 1)[1].split())
                elif line.startswith('# variants:'):
                    variants.extend(line.split(':', 1)[1].split())
                elif line.startswith('# opt-in:'):
                    opt_in = line.split(':', 1)[1].strip()
                elif line.startswith('# tier:'):
                    tier = line.split(':', 1)[1].strip()
                elif line.startswith('# fast:'):
                    fast.extend(line.split(':', 1)[1].split())
                elif line.startswith('# out-of-line:'):
                    out_of_line.extend(line.split(':', 1)[1].split())
                elif found := SCOPED_LINE.fullmatch(line):
                    named = found['variants']
                    scoped.append((found['kind'], None if named is None else named.split(), found['why'].strip()))
                elif line.startswith(tuple(f'# {kind}' for kind in SCOPED)):
                    raise ValueError(f'{script.parent.name}: `{line}` is no `# KIND: why` or '
                                     '`# KIND (variant...): why` line')
                elif line == '# serial':
                    serial = True
                elif line and not line.startswith('#'):
                    break
        name = script.parent.name
        if tier not in (None, 'full'):
            raise ValueError(f'{name}: unknown tier {tier!r}; only `# tier: full` is known')
        if unknown := [v for v in fast if v not in variants]:
            raise ValueError(f'{name}: `# fast:` names no variant {" ".join(unknown)}')
        for kind, named, why in scoped:
            if kind == 'requires':
                for tool in why.split():
                    if tool not in ('zig', 'kova-threads', 'linux:zig', 'linux:kova-threads'):
                        raise ValueError(f'{name}: unknown required tool {tool!r}')
            if not why:
                raise ValueError(f'{name}: `# {kind}` says no why')
            if named == []:
                raise ValueError(f'{name}: `# {kind} ()` names no variant')
            if unknown := [v for v in named or () if v not in variants]:
                raise ValueError(f'{name}: `# {kind} (…)` names no variant {" ".join(unknown)}')

        def covering(variant):
            found = [(kind, value) for kind, named, value in scoped if named is None or variant in named]
            kinds = [kind for kind, _ in found]
            if twice := next((kind for kind in kinds if kinds.count(kind) > 1), None):
                raise ValueError(f'{name}: more than one `# {twice}` line covers {variant or "the probe"}')
            only = tuple((kind, value) for kind, value in found if kind in ONLY)
            tools = tuple(tool for kind, value in found if kind == 'requires' for tool in value.split())
            return cls(script, tuple(needs), serial, opt_in, variant=variant, only=only, tools=tools,
                       links=tuple(k for k in kinds if k.startswith('links-')),
                       fast=tier is None and (not fast or variant in fast), out_of_line=tuple(out_of_line))

        return [covering(v) for v in variants or ['']]


# What a probe needs of the machine it runs on, by its header: `# KIND: why` (every variant) or
# `# KIND (variant…): why` (those). Each kind: how a skip elsewhere starts, and whether this machine has it.
ONLY = {'linux-only': ('Linux only', lambda: sys.platform == 'linux'),
        'x86-64-only': ('x86-64 only', lambda: platform.machine() in ('x86_64', 'AMD64')),
        'links-macos': ('no macOS archives', lambda: not no_macos_archives()),
        'emscripten': ('no Emscripten', lambda: shutil.which('emcc') is not None),
        'android-ndk': ('no Android NDK', lambda: has_android_ndk())}
SCOPED = (*ONLY, 'links-linux', 'requires')
SCOPED_LINE = re.compile(rf'# (?P<kind>{"|".join(SCOPED)})(?: \((?P<variants>[^)]*)\))?:(?P<why>.*)')


def has_android_ndk():
    sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'tools'))
    import build_android
    try:
        return bool(build_android.toolchain())
    except SystemExit:
        return False


def platform_skips(probes):
    """The probes that can't run on this system or machine, each with why: those a `# linux-only` line covers on any
    system but Linux, those an `# x86-64-only` line covers on any machine but x86-64, those a `# links-macos` line
    covers in a hosted job without the macOS archives, and those an `# emscripten` or `# android-ndk` line covers
    without its SDK."""
    skips = {p: '; '.join(f'{ONLY[kind][0]}: {why}' for kind, why in p.only if not ONLY[kind][1]()) for p in probes}
    return {p: why for p, why in skips.items() if why}


def required_tools(probes, skipped):
    return {tool.removeprefix('linux:') for p in probes if p not in skipped for tool in p.tools
            if sys.platform == 'linux' or not tool.startswith('linux:')}


def discover(root, filter_value, *, listing=False, static_only=False, tier='full'):
    prefixes = None if filter_value is None else tuple(filter_value.split(','))
    if prefixes is not None and not all(prefixes):
        raise ValueError('--filter requires nonempty comma-separated prefixes')
    paths = root.glob('static-runtime/probe.sh' if static_only else '*/probe.sh')
    probes = sorted((p for path in paths for p in Probe.read(path)), key=lambda p: p.name)
    if not probes:
        raise ValueError('no native probes found')
    if len({p.name for p in probes}) != len(probes):
        raise ValueError('duplicate native probe names')
    if tier == 'fast':
        probes = [p for p in probes if p.fast]

    def matches(probe, prefix):
        return probe.name.startswith(prefix) and (not probe.opt_in or prefix.startswith(probe.opt_in))

    if prefixes is None:
        return [p for p in probes if listing or not p.opt_in]
    for prefix in prefixes:
        if not any(matches(p, prefix) for p in probes):
            raise ValueError(f'no native probes match {prefix!r}' + (' in the fast tier' if tier == 'fast' else ''))
    return [p for p in probes if any(matches(p, prefix) for prefix in prefixes)]


def missing_tool(needs):
    cc = os.environ.get('CC', '').split()
    for need in needs:
        if need == 'loopback':
            try:
                with socket.socket() as listener:
                    listener.bind(('127.0.0.1', 0))
            except OSError:
                return need
            continue
        if need.startswith('cc:'):
            need = cc[0] if cc else need.split(':', 1)[1]
        if not any(shutil.which(tool) for tool in need.split('|')):
            return need
    return None


@dataclass(frozen=True)
class Result:
    verdict: str
    wall: float = 0
    cpu: float = 0
    detail: str = ''
    log: Path | None = None


# Bash's message for an expansion error, as `probe.sh: line 9: flags[@]: unbound variable`. Bash 3.2 (macOS's) ends
# the script there with the status of its EXIT trap, 0 after a successful cleanup, so a probe that stopped half way
# would pass.
SHELL_ERROR = re.compile(rb'^\S+: line \d+: .*(?:unbound variable|bad substitution)$', re.M)


def hidden_shell_error(log):
    """The first expansion error in a probe's log, which its exit status may hide; None if there is none."""
    found = SHELL_ERROR.search(log.read_bytes())
    return found and found[0].decode(errors='replace')


class Interrupted(Exception):
    pass


def stop_children(active):
    # Each watchdog forwards TERM, then reaps even children that left its group.
    for pid in active:
        with suppress(ProcessLookupError):
            os.kill(pid, signal.SIGTERM)
    for _, child, _, _ in active.values():
        child.wait()


def skips(values, probes, root):
    """`--skip NAME: why` values as probe → why; NAME is a probe or its family, which skips every variant."""
    known = {name for p in discover(root, None, listing=True) for name in (p.name, p.script.parent.name)}
    reasons = {}
    for value in values:
        name, _, why = value.partition(':')
        name, why = name.strip(), why.strip()
        if not why:
            raise ValueError(f'--skip {value!r}: say why, as `NAME: why`')
        if name not in known:
            raise ValueError(f'--skip {value!r}: no native probe or family is named {name!r}')
        reasons.update((p, why) for p in probes if name in (p.name, p.script.parent.name))
    return reasons


def run(probes, jobs, kova, zig, scratch, report, interrupted, skipped=None):
    pending, active, results = deque(probes), {}, {}
    skipped = skipped or {}
    next_report = iter(probes)
    current = next(next_report, None)
    try:
        while pending or active:
            if interrupted():
                raise Interrupted
            while pending and len(active) < jobs:
                probe = pending[0]
                # A serial probe is a barrier: drain before it and wait for it to finish.
                if active and (probe.serial or next(iter(active.values()))[0].serial):
                    break
                pending.popleft()
                if probe in skipped:
                    results[probe] = Result('skipped', detail=skipped[probe])
                    continue
                if missing := missing_tool(probe.needs):
                    results[probe] = Result('skipped', detail=f'missing {missing}')
                    continue
                work = scratch / probe.name
                work.mkdir(mode=0o700)
                log = scratch / (probe.name + '.log')
                # Like the old serial driver: reuse the same std C cache within
                # a run, without writing in the user's cache or other runs' caches.
                env = dict(os.environ, TMPDIR=str(work), XDG_CACHE_HOME=str(scratch / 'cache'),
                           KOVA_TEST_FRESH='1')
                if probe.out_of_line:
                    env['KOVA_INTERNAL_OUT_OF_LINE'] = ','.join(probe.out_of_line)
                start = time.monotonic()
                command = ['bash', probe.script, kova, zig, work]
                if probe.variant:
                    command.append(probe.variant)
                with log.open('wb') as output:
                    child = subprocess.Popen(
                        [sys.executable, '-EB', Path(__file__).with_name('watchdog.py').resolve(),
                         'timeout', '--verbose', '--kill-after=5', '750', *command],
                        cwd=work, env=env, stdin=subprocess.DEVNULL, stdout=output,
                        stderr=subprocess.STDOUT, start_new_session=True)
                active[child.pid] = probe, child, start, log
            if active:
                pid, status, usage = os.wait4(-1, os.WNOHANG)
                if pid:
                    probe, child, start, log = active.pop(pid)
                    code = child.returncode = os.waitstatus_to_exitcode(status)
                    detail = f'exit {code}'
                    if not code and (hidden := hidden_shell_error(log)):
                        code, detail = 1, f'exit 0 after a shell error: {hidden}'
                    results[probe] = Result('failed' if code else 'passed', time.monotonic() - start,
                                            usage.ru_utime + usage.ru_stime, detail, log)
                else:
                    time.sleep(0.02)
            while current in results:
                report(current, results[current])
                current = next(next_report, None)
    finally:
        stop_children(active)
    return results


def print_result(probe, result):
    if result.log is not None:
        print(f'\n== {probe.name} ==', flush=True)
        with result.log.open('rb') as output:
            shutil.copyfileobj(output, sys.stdout.buffer)
        sys.stdout.buffer.flush()
    if result.verdict != 'passed':
        print(f'{probe.name}: {result.verdict} ({result.detail})', flush=True)


def verify_install(kova, tools):
    # facts_check pins its own copy. Check the paths the probes actually use,
    # not only the originals measured by the caller.
    if not (expected := os.environ.get('KOVA_PROBE_COMPILER')):
        return
    binaries = {kova: expected}
    if 'kova-threads' in tools:
        binaries[kova.with_name('kova-threads')] = os.environ['KOVA_PROBE_THREADS']
    for binary, digest in binaries.items():
        with binary.open('rb') as f:
            if binary.is_symlink() or hashlib.file_digest(f, 'sha256').hexdigest() != digest:
                raise ValueError(f'wrong probe compiler: {binary}')
    if release := os.environ.get('KOVA_PROBE_RELEASE'):
        if not kova.samefile(release):
            raise ValueError(f'wrong release probe compiler: {release}')
    if runtime := os.environ.get('KOVA_SELFHOST_RUNTIME_BIN'):
        if not kova.with_name('kova-runtime').samefile(Path(runtime) / 'kova-runtime'):
            raise ValueError('wrong adjacent probe runtime')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova', nargs='?', type=Path, help='installed kova')
    parser.add_argument('zig', nargs='?', type=Path, help='Zig executable for probes that invoke it')
    parser.add_argument('--list', action='store_true', help='list probes without running them')
    parser.add_argument('--filter', help='comma-separated probe name prefixes')
    parser.add_argument('--tier', choices=('fast', 'full'), default='full',
                        help='fast: leave out the probes and variants marked for the full tier only (default: full)')
    parser.add_argument('--skip', action='append', default=[], metavar='NAME: WHY',
                        help='skip a probe, or every variant of a family, saying why (repeatable)')
    parser.add_argument('--static-only', action='store_true', help=argparse.SUPPRESS)
    parser.add_argument('--jobs', type=int, choices=(1, 2, 3), default=2,
                        help='maximum probes at once (default: 2)')
    parser.add_argument('--timings', type=Path, default=Path('kova-out/native-probes.tsv'),
                        help='output TSV (default: kova-out/native-probes.tsv)')
    args = parser.parse_args()
    try:
        probes = discover(Path(__file__).resolve().parent, args.filter, listing=args.list,
                          static_only=args.static_only, tier=args.tier)
        skipped = {**platform_skips(probes), **skips(args.skip, probes, Path(__file__).resolve().parent)}
    except ValueError as error:
        parser.error(str(error))
    if args.list:
        for probe in probes:
            print(probe.name + (f' (opt-in: {probe.opt_in})' if probe.opt_in else '')
                  + ('' if probe.fast else ' (tier: full)') + ''.join(f' ({ONLY[kind][0]})' for kind, _ in probe.only))
        return 0
    if args.kova is None:
        parser.error('kova is required unless listing')
    kova = args.kova.resolve(strict=True)
    tools = required_tools(probes, skipped)
    for name in sorted(tools):
        path = args.zig if name == 'zig' else kova.with_name(name)
        if not path or not path.is_file() or not os.access(path, os.X_OK):
            parser.error(f'selected probes require executable {name}: {path or "not supplied"}')
    verify_install(kova, tools)
    no_core_dumps()
    stop = 0

    def on_signal(signum, _frame):
        nonlocal stop
        stop = signum

    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, on_signal)
    start = time.monotonic()
    if missing := missing_tool(('bash', 'dirname', 'realpath', 'mktemp', 'rm', 'timeout')):
        results = dict.fromkeys(probes, Result('skipped', detail=f'missing {missing}'))
        for probe, result in results.items():
            print_result(probe, result)
    else:
        try:
            with tempfile.TemporaryDirectory(prefix='kova-native-probes.', dir='/var/tmp') as scratch:
                results = run(probes, args.jobs, kova,
                              args.zig.resolve(strict=True) if args.zig else '',
                              # Resolved: macOS's /var/tmp is a link to /private/var/tmp, which kova names.
                              Path(scratch).resolve(), print_result, lambda: stop, skipped)
        except Interrupted:
            return 128 + stop
    verify_install(kova, tools)
    wall = time.monotonic() - start
    args.timings.parent.mkdir(parents=True, exist_ok=True)
    with args.timings.open('w') as tsv:
        tsv.write('probe\tstatus\twall_s\tcpu_s\n')
        for probe in probes:
            r = results[probe]
            tsv.write(f'{probe.name}\t{r.verdict}\t{r.wall:.3f}\t{r.cpu:.3f}\n')
    slowest = sorted((p for p in probes if results[p].log is not None),
                     key=lambda p: -results[p].wall)[:10]
    print(f'\nnative-probes: {wall:.2f} s wall, {sum(r.cpu for r in results.values()):.2f} s CPU; timings: {args.timings}')
    if slowest:
        print('slowest probes (wall / CPU):')
        for p in slowest:
            print(f'  {results[p].wall:7.2f} / {results[p].cpu:7.2f} s  {p.name}')
    print('skip external Zig interoperability: not run by native probes')
    counts = Counter(r.verdict for r in results.values())
    print(f"\nnative-probes: {counts['passed']} passed, {counts['failed']} failed, {counts['skipped']} skipped")
    return (128 + stop) if stop else int(counts['failed'] != 0)


if __name__ == '__main__':
    sys.exit(main())
