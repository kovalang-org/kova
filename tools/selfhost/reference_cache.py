"""Store complete case traces; individual actions share fixture state and scheduling."""

import errno
import json
import os
from pathlib import Path
import shlex
import shutil
import stat
import tempfile

import baseline
import oracle

STORE = Path('/var/tmp') / f'kova-command-cache-{os.geteuid()}'


def tree_inputs(root):
    for path in sorted(root.rglob('*')):
        mode = path.lstat().st_mode
        if stat.S_ISLNK(mode):
            value = os.readlink(path)
        elif stat.S_ISREG(mode):
            value = baseline.file_digest(path)
        elif stat.S_ISDIR(mode):
            value = None
        else:
            raise ValueError(f'unsupported cache input: {path}')
        yield path.relative_to(root).as_posix(), mode, value


def environment_inputs():
    env = oracle.controls()
    tools = (*shlex.split(env['CC'].strip() or 'cc')[:1], 'git', 'ar', 'ld', 'as', 'clang', 'qemu-x86_64')
    roots = [(path, 0) for tool in tools if (path := shutil.which(tool, path=env['PATH']))]
    for key in ('SDKROOT', 'DEVELOPER_DIR', 'CPATH', 'C_INCLUDE_PATH', 'LIBRARY_PATH'):
        roots.extend((p, 100) for p in env.get(key, '').split(os.pathsep) if p)
    return [env, list(os.uname()), baseline.cpu_identity(env), sorted(os.getgroups()), baseline.tool_files(roots)]


class ReferenceCache:
    def __init__(self, store, reference, runner, sidecars, commands):
        baseline.private_store(store)
        self.namespace = store / baseline.digest([
            list(tree_inputs(reference.parent)), baseline.file_digest(runner), sidecars, commands,
            environment_inputs(), *(baseline.file_digest(Path(file)) for file in (__file__, oracle.__file__)),
        ])
        self.namespace.mkdir(exist_ok=True)

    def entry(self, case):
        return self.namespace / baseline.digest([
            case.relative_to(oracle.CASES).as_posix(), list(tree_inputs(case)),
        ])


def relocatable(files, root):
    # Unlike argv and streams, written files are compared without relocation.
    # Rerun the few cases that write their actual workspace into those files.
    prefix = os.fsencode(root) + b'/'
    for value in files:
        if isinstance(value, Path):
            value = value.read_bytes()
        if isinstance(value, bytes) and prefix in value:
            return False
    return True


def publish(entry, trace, root, window):
    # A reader sees either no case or all of its actions and scheduling data.
    # Same-key writers may both finish; the first complete directory wins.
    with tempfile.TemporaryDirectory(prefix='.trace-', dir=entry.parent) as stage:
        pending = Path(stage) / 'case'
        shutil.copytree(trace, pending, symlinks=True)
        (pending / 'cache.json').write_text(json.dumps([str(root), window]))
        try:
            pending.rename(entry)
        except OSError as error:
            if error.errno not in (errno.EEXIST, errno.ENOTEMPTY) or not entry.is_dir():
                raise
