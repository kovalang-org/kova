"""Independent expectations for core executions, alongside the live LLVM checks."""
from contextlib import contextmanager
from contextvars import ContextVar
from dataclasses import dataclass
import hashlib
import json
from pathlib import Path


# Observe the actual commands, including later launches of returned binaries. Each
# section runs synchronously in its own worker. Copy outcomes before run_kova
# removes the package banner; even a successful extra command must be counted.
_recording = ContextVar('core_recording', default=None)


@dataclass(frozen=True)
class Action:
    cwd: Path
    argv: tuple[str, ...]
    stdout: bytes
    stderr: bytes = b''
    status: int = 0
    stdin: bytes | None = None


@contextmanager
def expect(section, actions):
    actions = list(actions)
    seen = []
    token = _recording.set(seen)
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
    if (seen := _recording.get()) is not None:
        if options.get('stdin') is not None or options.get('executable') is not None:
            raise AssertionError(f'unexpected redirection: {result.args}')
        seen.append(Action(Path(options['cwd']), tuple(map(str, result.args)), result.stdout,
                           result.stderr, result.returncode, options.get('input')))


# bench/build_scale/gen.py, seed 964. Starting at 1, fold its Python reference
# over each stage's (salt, offset, factor) in main's module order. Each module
# also tests the independent fold from 17. Cross-checked against the LLVM probe
# from 2dabda44b17ed670bff1783f3aec3f1e72bf2d24 at source 535aabdc6cc8.
# Pin the generated package, not just the generator or the final score.
SCALE = {
    10_000: (12, 14159273347287839628, 'ae2ad16fd9442c6407c088f6db80926fc0784e6ff601be47bee235a13c23f7f8'),
    100_000: (120, 5166201319252618644, '4467766ba61a534da7e27bf7532fd781acfd3d47f4caa9ccc030bfe00d85e381'),
}


def scale_source(source, size):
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
    if digest.hexdigest() != SCALE[size][2]:
        raise AssertionError(f'changed scale package {size}: {digest.hexdigest()}')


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
