"""Independent expectations for core executions, alongside the live LLVM checks."""
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass
import hashlib
import json
import os
import re
from pathlib import Path

from source_layout import program_name


# Observe the actual commands, including later launches of returned binaries. Each
# section runs synchronously in its own worker. Copy outcomes before run_kova
# removes the package banner; even a successful extra command must be counted.
_recording = ContextVar('core_recording', default=None)


@dataclass(frozen=True)
class Action:
    cwd: Path
    argv: tuple[str, ...]
    stdout: bytes | re.Pattern[bytes] | None
    stderr: bytes = b''
    status: int = 0
    stdin: bytes | None = None
    env: tuple[tuple[str, str], ...] = ()


@contextmanager
def expect(section, actions, on_command=None):
    actions = list(actions)
    seen = []
    token = _recording.set((actions, seen, on_command))
    try:
        yield
    finally:
        _recording.reset(token)
    if len(actions) != len(seen):
        raise AssertionError(f'{section}: expected {len(actions)} commands, got {len(seen)}')
    for ordinal, (want, got) in enumerate(zip(actions, seen), 1):
        if got != want:
            raise AssertionError(f'{section} command {ordinal}: expected {want}, got {got}')


def observe(result, options):
    if (recording := _recording.get()) is not None:
        actions, seen, on_command = recording
        if options.get('stdin') is not None or options.get('executable') is not None:
            raise AssertionError(f'unexpected redirection: {result.args}')
        want = actions[len(seen)] if len(seen) < len(actions) else None
        stdout = result.stdout
        if stdout is None:
            sink = options.get('stdout')
            if not hasattr(sink, 'fileno') or not os.path.samefile(sink.fileno(), '/dev/full'):
                raise AssertionError(f'unexpected stdout sink: {result.args}')
        elif want and isinstance(want.stdout, re.Pattern) and want.stdout.fullmatch(stdout):
            stdout = want.stdout
        env = options.get('env') or {}
        selected = tuple((key, env.get(key)) for key, _ in want.env) if want else ()
        seen.append(Action(Path(options['cwd']), tuple(map(str, result.args)), stdout,
                           result.stderr, result.returncode, options.get('input'), selected))
        if on_command:
            on_command(seen[-1])


# bench/build_scale/gen.py, seed 964. Starting at 1, fold its Python reference
# over each stage's (salt, offset, factor) in main's module order. Each module
# also tests the independent fold from 17. Cross-checked against the LLVM probe
# from 2dabda44b17ed670bff1783f3aec3f1e72bf2d24 at source 535aabdc6cc8.
# Pin the generated package, not just the generator or the final score.
SCALE = {
    10_000: (12, 14159273347287839628, 'ae2ad16fd9442c6407c088f6db80926fc0784e6ff601be47bee235a13c23f7f8'),
    100_000: (120, 5166201319252618644, '4467766ba61a534da7e27bf7532fd781acfd3d47f4caa9ccc030bfe00d85e381'),
}


def tree_digest(source):
    digest = hashlib.sha256()
    for path in sorted(source.rglob('*'), key=str):
        if path.is_symlink():
            raise AssertionError(f'unexpected link: {path}')
        if path.is_dir() and any(path.iterdir()):
            continue
        if not path.is_file():
            raise AssertionError(f'unexpected package entry: {path}')
        digest.update(path.relative_to(source).as_posix().encode() + b'\0')
        digest.update(hashlib.sha256(path.read_bytes()).digest())
    return digest.hexdigest()


def scale_source(source, size):
    digest = tree_digest(source)
    if digest != SCALE[size][2]:
        raise AssertionError(f'changed scale package {size}: {digest}')


def scale_actions(kova, out):
    for size, (roots, score, _) in SCALE.items():
        source = str(out / f'scale-{size}')
        native = out / f'dev-scale-{size}'
        llvm = out / f'dev-scale-{size}-llvm'
        tests = out / f'dev-scale-{size}-llvm-tests'
        banner = f'package scale at {source}\n'.encode()
        output = f'{score}\n'.encode()
        rows = ''.join(f'pass  src/m{i:03}.test.kova "deterministic evaluation m{i:03}"\n' for i in range(roots))
        report = (rows + f'{roots} tests: {roots} passed, 0 failed\n').encode()
        run = Action(native, (str(native / 'scale'),), output)
        yield Action(native, (str(kova.native), 'build', '--internal-verify-lowered', '--out-dir=.', source), b'scale\n', banner)
        yield run
        yield Action(native, (str(kova.native), 'test', '--internal-verify-lowered', source), report, banner)
        yield Action(llvm, (str(kova.llvm), '--internal-llvm', '--out-dir=.', source), b'scale\n', banner)
        yield run
        yield Action(llvm, (str(llvm / 'scale'),), output)
        yield Action(tests, (str(kova.llvm), '--internal-llvm-tests', source), report, banner)


def scale_files(out):
    directories = {out / 'cache', out / 'reports'}
    for size in SCALE:
        source = out / f'scale-{size}'
        scale_source(source, size)
        directories.add(source)
        for suffix, expected in (('', {'scale'}), ('-llvm', {'-core.ll', 'scale'}), ('-llvm-tests', {'-core.ll'})):
            directory = out / f'dev-scale-{size}{suffix}'
            directories.add(directory)
            files = set()
            for path in directory.iterdir():
                if path.is_symlink():
                    raise AssertionError(f'unexpected link: {path}')
                if suffix and path.name == 'llvm-cache' and path.is_dir():
                    continue
                if not path.is_file():
                    raise AssertionError(f'expected file: {path}')
                files.add(path.name)
            if files != expected:
                raise AssertionError(f'{directory}: expected {expected}, got {files}')
    for path in out.iterdir():
        if path not in directories or path.is_symlink() or not path.is_dir():
            raise AssertionError(f'unexpected scale output: {path}')


def scale_report(directory, before, source, action):
    after = set(directory.iterdir())
    if not before < after or len(after) != len(before) + 1:
        raise AssertionError(f'expected one new report for {source} {action}: {before} -> {after}')
    path, = after - before
    if path.is_symlink() or not path.is_file():
        raise AssertionError(f'unexpected report: {path}')
    record = json.loads(path.read_bytes())
    if (record['input'], record['action'], record['tier']) != (str(source), action, 'dev'):
        raise AssertionError(f'wrong scale report for {source} {action}: {record}')
    return record


def scale_receipts():
    return [f'core casebook: scale {size} source={digest} score={score} tests={roots} native+LLVM'
            for size, (roots, score, digest) in SCALE.items()]


# The written snapshots supply every test name, order and result. The four
# main programs and bench/set check their own answers and exit silently.
# Cross-checked with the same LLVM probe as scale. Pin the ordered groups
# (including which tests get a second LLVM pass) and every fixture file.
ITERATION_DIGEST = '7011ac8220d2d89be893efd8d04c66d84e2586bd78b529872af27da6f2735a0d'
ITERATION_RECEIPT = f'core casebook: iteration source={ITERATION_DIGEST} commands=238 native+LLVM'


def receipts():
    return [*scale_receipts(), ITERATION_RECEIPT, WORKLOADS_RECEIPT]


# One-based test positions from the fixtures' `panics` declarations. These
# print "pass" too, but must not become ordinary returns in the backend report.
PANICS = {
    'dev_core_empty_array_cleanup': (2,), 'native_owning_ingest': (2,),
    'dev_core_ingest_edges': (4, 5, 6), 'dev_core_chunk_fault': (1,),
    'heaps_nan': (1, 2, 3, 4, 5, 6, 7),
}


class Images:
    def __init__(self, section, kova, out):
        self.out = out
        self.native = str(kova.native)
        self.llvm = str(kova.llvm)
        self.actions = []
        self.copies = {}
        self.reports = {}
        self.seen = set()
        self.section = section
        self.sources = {}

    def observe(self, action):
        if action not in self.reports:
            return  # The sequence check rejects any unexpected command or output.
        source, kind, results = self.reports[action]
        directory = action.cwd / 'routes' if action.cwd.parent == self.out / 'iteration-heap' else self.out / 'reports'
        new = set(directory.iterdir()) - self.seen
        if len(new) != 1:
            raise AssertionError(f'expected one new report for {action.argv}, got {new}')
        path, = new
        self.seen.add(path)
        if path.is_symlink() or not path.is_file() or path.suffix != '.jsonl':
            raise AssertionError(f'unexpected report: {path}')
        record = json.loads(path.read_bytes())
        tier = 'release' if '--release' in action.argv else 'dev'
        runtime = ({'sanitized': 'address'} if '--sanitize' in action.argv else
                   {'checked_heap': {}} if '--internal-checked-heap' in action.argv else {'plain': {}})
        expected = dict(input=str(source), action=kind, tier=tier, runtime=runtime, root_results=results,
                        test_executions=[r != 'fail' for r in results] if results else None)
        if any(record[key] != value for key, value in expected.items()):
            raise AssertionError(f'wrong {self.section} report: expected {expected}, got {record}')

    def files(self):
        for source, digest in self.sources.items():
            if tree_digest(source) != digest:
                raise AssertionError(f'changed {self.section} source: {source}')
        for copy, digest in self.copies.items():
            if tree_digest(copy) != digest:
                raise AssertionError(f'changed {self.section} copy: {copy}')
        files = set(self.seen)
        caches = {self.out / 'cache'}
        for action in self.actions:
            if action.argv[0] == self.llvm:
                files.add(action.cwd / '-core.ll')
                caches.add(action.cwd / 'llvm-cache')
            elif action.argv[0] != self.native:
                files.add(Path(action.argv[0]))
            if action.cwd.parent == self.out / 'iteration-heap':
                caches.add(action.cwd / 'cache')
        directories = {parent for path in [*files, *self.copies] for parent in path.parents if parent.is_relative_to(self.out)}
        # A test can run outside its fixture and leave an empty working directory.
        directories.update(action.cwd for action in self.actions if action.cwd not in self.copies)
        allowed_dirs = directories | self.copies.keys() | caches
        for directory in directories:
            for path in directory.iterdir():
                allowed = path in files if path.is_file() else path.is_dir() and path in allowed_dirs
                if path.is_symlink() or not allowed:
                    raise AssertionError(f'unexpected {self.section} output: {path}')
        for path in files:
            if not path.is_file():
                raise AssertionError(f'missing {self.section} output: {path}')


class Iteration(Images):
    def __init__(self, kova, out, root, cases, owning, programs, hosted, corpus):
        super().__init__('iteration', kova, out)
        fixtures = root / 'tests/cases'
        inputs = [fixtures / 'native' / case for case in cases]
        inputs.extend(fixtures / 'native' / f'dev_core_{name}' for name in programs)
        inputs.extend(root / case for case, _ in hosted)
        inputs.extend(fixtures / case for case in corpus)
        bench = root / 'bench/set/kova'
        self.sources = {source: tree_digest(source) for source in [*inputs, bench]}
        manifest = (cases, owning, programs, hosted, corpus, list(self.sources.values()))
        digest = hashlib.sha256(json.dumps(manifest).encode()).hexdigest()
        if digest != ITERATION_DIGEST:
            raise AssertionError(f'changed iteration fixtures: {digest}')

        heap, asan = '--internal-checked-heap', '--sanitize'
        work = out / 'iteration-heap'
        for case in cases:
            source = fixtures / 'native' / case
            cwd = work / f'native-{case}'
            self.tests(source, cwd / case, (*self.tier(case), heap), native=cwd)
        cwd = work / 'bench-set-kova'
        copy = cwd / 'src-package/kova'
        self.copies[copy] = self.sources[bench]
        self.build(cwd, copy, 'set', (heap,))
        for case in cases:
            source = fixtures / 'native' / case
            copy = out / f'iteration-asan-{case}'
            if case in owning:
                self.tests(source, copy, (*self.tier(case), heap), llvm=out / f'{copy.name}-heap-llvm')
            self.tests(source, copy, (asan, *self.tier(case)), native=copy, llvm=out / f'{copy.name}-llvm')
        for tier, flags in [('dev', ()), ('release', ('--release',))]:
            for suffix, extra in [('', ()), ('-heap', (heap,))]:
                for name in programs:
                    source = fixtures / 'native' / f'dev_core_{name}'
                    self.build(out / f'{tier}-{name}{suffix}', source / 'main.kova', 'main', flags + extra)
        for case, _ in hosted:
            source = root / case
            for tier in ((), ('--release',)):
                for mode in (heap, asan):
                    flags = (*tier, mode)
                    self.tests(source, source, flags, native=out, llvm=out / f'{source.name}{"".join(flags)}-llvm')
        for case in corpus:
            source = fixtures / case
            copy = out / ('corpus-' + case.replace('/', '-'))
            self.tests(source, copy, (*self.tier(source.name), heap), native=copy, llvm=out / f'{copy.name}-llvm')

    @staticmethod
    def tier(case):
        return () if case.startswith('dev_') else ('--release',)

    def tests(self, source, copy, flags, *, native=None, llvm=None):
        if source != copy:
            self.copies[copy] = self.sources[source]
        snapshot = (source / 'expected.txt').read_bytes().split(b'\n\n', 1)[0].rstrip()
        output, status = snapshot.rsplit(b'exit: ', 1)
        if status != b'0':
            raise AssertionError(f'unexpected test status: {source}')
        # Standalone tests name their target in the first pass row. Don't
        # ask the runner's target selector which file it should have chosen.
        package = (source / 'kova.toml').is_file()
        arg = copy if package else copy / output.split()[1].decode()
        banner = f'package {program_name(source)} at {copy}\n'.encode() if package else b''
        if native:
            local = native == copy
            argv = (self.native, 'test', '--internal-verify-lowered', *flags, str(arg.relative_to(copy) if local else arg))
            action = Action(native, argv, output, b'' if local else banner)
            self.actions.append(action)
            panics = PANICS.get(source.name, ())
            results = ['expected_panic' if i in panics else 'pass' for i in range(1, len(output.splitlines()))]
            self.reports[action] = (copy, 'tests', results)
        if llvm:
            self.actions.append(Action(llvm, (self.llvm, '--internal-llvm-tests', *flags, str(arg)), output, banner))

    def build(self, cwd, source, name, flags):
        # set is a checking-heap smoke run only. Written cases run twice
        # natively: once against their snapshot and again alongside LLVM.
        banner = f'package set at {source}\n'.encode() if name == 'set' else b''
        args = ('--out-dir=.', *flags, str(source))
        output = f'{name}\n'.encode()
        build = Action(cwd, (self.native, 'build', '--internal-verify-lowered', *args), output, banner)
        self.reports[build] = (source if name == 'set' else source.parent, 'build', None)
        run = Action(cwd, (str(cwd / name),), b'')
        self.actions.extend((build, run))
        if name != 'set':
            llvm = cwd.with_name(cwd.name + '-llvm')
            self.actions.extend((Action(llvm, (self.llvm, '--internal-llvm', *args), output), run,
                                 Action(llvm, (str(llvm / name),), b'')))


# Written snapshots and the frozen benchmark manifest, checked against the
# same LLVM probe as scale. The generated LOC tree includes an empty file
# and a generated Zig file that must not be counted.
WORKLOADS_DIGEST = '7d720b4ddde5f7e2239ea6e5748b7de9ea92384d7b47f133d6bc84273f83caae'
WORKLOADS_RECEIPT = f'core casebook: workloads source={WORKLOADS_DIGEST} commands=98 native+LLVM'
LOC_TREE = 'fec8eb3f71cd84fa100e24107e842e5efc14e2a3265dbadc8f84e934c48523b2'


class Workloads(Images):
    def __init__(self, kova, out, root):
        super().__init__('workloads', kova, out)
        cases = root / 'tests/cases'
        error = cases / 'encoding/json_error_literal'
        hosted = [cases / name for name in ('native/dev_core_loc_merge', 'concurrency/dev_core_loc_jobs',
                                             'native/dev_core_lox_value_transfer')]
        loc = root / 'bench/loc/kova'
        self.sources = {path: tree_digest(path) for path in (error, *hosted, loc)}

        def copy(path, dest):
            self.sources[path] = self.copies[out / dest] = tree_digest(path)
            return out / dest

        hello = copy(cases / 'programs/hello', 'hello')
        encoding = copy(cases / 'encoding/json', 'json-cases')
        benchmark = copy(root / 'bench/json/kova', 'bench-json/kova')
        text = copy(root / 'bench/text_walks/kova', 'text-source/text_walks')
        loc_copy = copy(loc, 'loc-source')
        lox = copy(root / 'bench/lox/kova', 'lox-test-source/lox')
        scores = {'sieve': b'290478206525644\n', 'sort': b'725857544\n'}
        for name in scores:
            copy(root / f'bench/{name}/kova', f'{name}-source/kova')
        manifest = {str(p.relative_to(root)): digest for p, digest in self.sources.items()}
        digest = hashlib.sha256(json.dumps(manifest, sort_keys=True).encode()).hexdigest()
        if digest != WORKLOADS_DIGEST:
            raise AssertionError(f'changed workloads fixtures: {digest}')

        heap, asan = '--internal-checked-heap', '--sanitize'
        release = (heap, '--release')
        for label, source, target, flags in (
                ('json_error_literal', error, error, release), ('hello', cases / 'programs/hello', hello, release),
                ('encoding-json', cases / 'encoding/json', encoding, release),
                ('encoding-json-asan', cases / 'encoding/json', encoding, ('--release', asan))):
            cwd = out / f'{label}-test'
            self.tests(source, target, flags, cwd, out / f'{label}-test-llvm')

        for exe in self.build('hello-build', hello, 'hello', release):
            run = Action(exe.parent, (str(exe),), b'hello, world\n', env=(('XDG_CACHE_HOME', str(out / 'cache')),))
            self.actions.extend((run, Action(exe.parent, run.argv, None, b'no space left on the device\n', 1),
                                 Action(exe.parent, run.argv, run.stdout,
                                        env=(('HOME', ''), ('XDG_CACHE_HOME', '')))))
        for exe in self.build('json-main-build', benchmark, 'json', (heap,)):
            self.actions.append(Action(exe.parent, (str(exe),), b''))
        binaries = self.build('dev-text-walks-heap', text, 'text_walks', (heap,))
        for variant, score in [('lines', 317232048), ('split', 317652054), ('words', 317232048)]:
            for exe in binaries:
                # Only the nanosecond counter varies.
                output = re.compile(fr'{score} [0-9]+\n'.encode())
                self.actions.append(Action(exe.parent, (str(exe), variant), output))

        self.copies[out / 'tree'] = LOC_TREE
        tree = (str(out / 'tree'),)
        table = b'Language\tFiles\tBlank\tComment\tCode\nKova\t2\t0\t0\t1\nZig\t1\t1\t1\t1\nTotal\t3\t1\t1\t2\n'
        for mode in (heap, asan):
            for exe in self.build('loc-' + mode[2:], loc_copy, 'loc', (mode,)):
                for args, workers, stderr in ((tree, '1', b''), (tree, '3', b''),
                                              ((), '1', 'usage: loc [--json] DIR…\n'.encode()),
                                              (tree, '0', b'loc: LOC_WORKERS must be a positive integer\n')):
                    self.actions.append(Action(exe.parent, (str(exe), *args), b'' if stderr else table,
                                               stderr, 2 if stderr else 0, env=(('LOC_WORKERS', workers),)))
        for target in (loc, *hosted, lox):
            source = root / 'bench/lox/kova' if target == lox else target
            for tier in ((), ('--release',)):
                for mode in (heap, asan):
                    flags = (*tier, mode)
                    self.tests(source, target, flags, out, out / f'{target.name}{"".join(flags)}-llvm')
        for name, score in scores.items():
            native, llvm = self.build('dev-' + name, out / f'{name}-source/kova', name, (heap,))
            run = Action(native.parent, (str(native),), score)
            self.actions.insert(-1, run)  # The frozen checksum check precedes the LLVM build.
            self.actions.extend((run, Action(llvm.parent, (str(llvm),), score)))

    def build(self, label, target, name, flags):
        cwd, llvm = self.out / label, self.out / (label + '-llvm')
        args = ('--out-dir=.', *flags, str(target))
        streams = f'{name}\n'.encode(), f'package {name} at {target}\n'.encode()
        build = Action(cwd, (self.native, 'build', '--internal-verify-lowered', *args), *streams)
        self.reports[build] = (target, 'build', None)
        self.actions.extend((build, Action(llvm, (self.llvm, '--internal-llvm', *args), *streams)))
        return cwd / name, llvm / name

    def tests(self, source, target, flags, cwd, llvm):
        package = (source / 'kova.toml').is_file()
        banner = f'package {program_name(source)} at {target}\n'.encode() if package else b''
        if (source / 'expected.txt').exists():
            snapshot = (source / 'expected.txt').read_bytes().split(b'\n\n', 1)[0].rstrip()
            output, status = snapshot.rsplit(b'exit: ', 1)
        else:
            # LOC and Lox have no snapshots. In these pinned packages every
            # top-level test must pass, in file and declaration order.
            rows = [f'pass  src/{path.name} {title}\n' for path in sorted((source / 'src').glob('*.test.kova'))
                    for title in re.findall(r'^test ("[^"]+")', path.read_text(), re.M)]
            output = (''.join(rows) + f'{len(rows)} tests: {len(rows)} passed, 0 failed\n').encode()
            status = b'0'
        results = [word.lower().decode() for word in re.findall(rb'^(pass|FAIL)  ', output, re.M)]
        arg = target if package else target / output.split()[1].decode()
        for directory, command in [(cwd, (self.native, 'test', '--internal-verify-lowered')),
                                   (llvm, (self.llvm, '--internal-llvm-tests'))]:
            expected = output
            if status == b'1':
                expected = output.replace(b'<kova>', os.fsencode(command[0])).replace(
                    b"' residual.test.kova\n", b"' " + os.fsencode(os.path.relpath(arg, directory)) + b'\n')
            action = Action(directory, (*command, *flags, str(arg)), expected, banner, int(status))
            self.actions.append(action)
            if directory == cwd:
                self.reports[action] = (target, 'tests', results)
