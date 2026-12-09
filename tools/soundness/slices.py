"""Deterministic input manifests and atomic report writes."""

from contextlib import contextmanager
import fcntl
import hashlib
import json
import os
from pathlib import Path
import tempfile


LOGS = {'check.out', 'run.out'}


class Stopped(Exception):
    """The invocation stopped before it could finish preparing a slice."""


def checkpoint(stopped):
    if stopped():
        raise Stopped


def row_files(root):
    for path in sorted(root.rglob('*')):
        if path.parent == root and path.name in LOGS:
            continue
        if path.is_symlink():
            raise ValueError(f'symlink in row inputs: {path}')
        if path.is_file():
            yield path.relative_to(root)


def json_text(value):
    return json.dumps(value, sort_keys=True, ensure_ascii=True) + '\n'


def digest_file(path, stopped):
    checkpoint(stopped)
    digest = hashlib.sha256()
    with path.open('rb') as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b''):
            checkpoint(stopped)
            digest.update(chunk)
    return digest.hexdigest()


def row_digest(root, stopped):
    checkpoint(stopped)
    digest = hashlib.sha256()
    for path in row_files(root):
        digest.update(json_text([path.as_posix(), digest_file(root / path, stopped)]).encode())
    return digest.hexdigest()


def make_plan(root, rows, size, kova, timeout, env, stopped):
    runtime = kova.parent / 'kova-runtime'
    return {
        'version': 3, 'rows': rows, 'slice_size': size,
        'inputs_sha256': {row: row_digest(root / row, stopped) for row in rows},
        'kova_sha256': digest_file(kova, stopped),
        'runtime_sha256': {f.relative_to(runtime).as_posix(): digest_file(f, stopped)
                           for f in runtime.rglob('*') if f.is_file()},
        'harness_sha256': {name: digest_file(Path(__file__).with_name(name), stopped)
                           for name in ('run.py', 'slices.py', 'driver.py', 'packs.py', 'packed.py')},
        'timeout': timeout,
        # heavy.sh's token names the window a slice runs in, not what it runs: each resume has its own
        'environment': {k: v for k, v in env.items() if k.startswith(('KOVA_', 'LD_', 'LC_'))
                        and not k.startswith('KOVA_HEAVY_')
                        or k in ('PATH', 'CC', 'ASAN_OPTIONS', 'LSAN_OPTIONS', 'UBSAN_OPTIONS', 'TSAN_OPTIONS')},
    }


def plan_id(plan):
    return hashlib.sha256(json_text(plan).encode()).hexdigest()


def shard_rows(plan, index):
    size = plan['slice_size']
    return plan['rows'][index * size:(index + 1) * size] if index >= 0 else []


def load(path):
    return json.loads(path.read_text(encoding='utf-8'))


def atomic_write(path, text):
    # A killed process cannot leave a half receipt. Merge ignores the temp files.
    with tempfile.NamedTemporaryFile(mode='w', encoding='utf-8', dir=path.parent, prefix='.', delete=False) as f:
        temp = Path(f.name)
        try:
            f.write(text)
            f.close()
            os.replace(temp, path)
        finally:
            temp.unlink(missing_ok=True)


@contextmanager
def lock(path):
    with path.open('a') as f:
        try:
            fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            raise ValueError(f'{path}: another worker holds this lock') from None
        yield


def require_plan(directory, plan):
    directory.mkdir(parents=True, exist_ok=True)
    path = directory / 'plan.json'
    with lock(directory / 'plan.lock'):
        if not path.exists():
            atomic_write(path, json_text(plan))
        elif load(path) != plan:
            raise ValueError(f'{path}: inputs, compiler or run recipe changed; use a new receipt directory')
