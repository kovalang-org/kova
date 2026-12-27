"""Run a compiler's checks over disposable copies of the cases and record what each one did."""

import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'tools'))
from executable import copy_executable  # noqa: E402

CASES = ROOT / 'tests/cases'
SIDECARS = ('std-prefix.image', 'std-hosted.pack', 'std-written.pack')
EPOCH = '946684800'


def controls():
    # Preserve the caller's tool search and SDK inputs, but do not
    # inherit compiler controls, Git configuration, language or compiler flags.
    env = {k: os.environ[k] for k in ('PATH', 'SDKROOT', 'DEVELOPER_DIR', 'MACOSX_DEPLOYMENT_TARGET',
                                     'CPATH', 'C_INCLUDE_PATH', 'LIBRARY_PATH') if k in os.environ}
    env.update(PATH=env.get('PATH', os.defpath), CC=os.environ.get('CC', 'cc'), LC_ALL='C', TZ='UTC',
               SOURCE_DATE_EPOCH=EPOCH, GIT_AUTHOR_DATE=f'{EPOCH} +0000',
               GIT_COMMITTER_DATE=f'{EPOCH} +0000', GIT_CONFIG_NOSYSTEM='1', GIT_CONFIG_GLOBAL=os.devnull,
               GIT_ATTR_NOSYSTEM='1', GIT_NO_REPLACE_OBJECTS='1')
    return env


def environment(root):
    env = controls()
    for key in ('HOME', 'TMPDIR', 'XDG_CACHE_HOME', 'XDG_CONFIG_HOME', 'XDG_DATA_HOME',
                'XDG_STATE_HOME', 'XDG_RUNTIME_DIR'):
        path = root / key.lower()
        path.mkdir(mode=0o700)
        env[key] = str(path)
    return env


def require_local_links(root):
    # A copied link must not send the compiler back to mutable inputs in
    # the original tree, even if the target currently lies within that tree.
    if root.is_symlink():
        raise ValueError(f'input directory is a symlink: {root}')
    for path in root.rglob('*'):
        if path.is_symlink() and (path.readlink().is_absolute() or not path.resolve().is_relative_to(root)):
            raise ValueError(f'input symlink leaves the copied tree: {path}')


def pin_times(path):
    for entry in (*path.rglob('*'), path):
        os.utime(entry, (int(EPOCH), int(EPOCH)), follow_symlinks=False)


class Side:
    def __init__(self, exe, runtime, root):
        self.exe, self.runtime, self.root = exe, runtime, root
        self.env = environment(runtime)
        self.cwd = root / 'input'
        self.cwd.mkdir()

    def __call__(self, *args, stdin=b'', cwd=None, program=None, extra=None, timeout=300):
        return subprocess.run([program or self.exe, *args], cwd=cwd or self.cwd,
                              env=self.env | (extra or {}), input=stdin, capture_output=True, timeout=timeout)


def install(compiler, target):
    """A copy of the compiler that finds no std image or packs beside it."""
    target.mkdir()
    exe = target / 'kova'
    copy_executable(compiler, exe)
    support = target / 'kova-runtime'
    original = compiler.parent / support.name
    if original.is_dir():
        shutil.copytree(original, support, ignore=shutil.ignore_patterns('std-prefix.image', 'std-*.pack'))
    return exe


def collect(exe, root, observe, receipt):
    """Use fresh directories at identical absolute path spellings."""
    active = root / 'active'
    active.mkdir()
    side = Side(exe, active, root)
    try:
        result = observe(side)
        if (active / 'receipts').exists():
            (active / 'receipts').rename(receipt)
        return result
    finally:
        shutil.rmtree(side.cwd)
        shutil.rmtree(active)


def inventory(root):
    for path in sorted(root.rglob('*')):
        name = path.relative_to(root).as_posix()
        if path.is_symlink():
            yield name, os.fsencode(os.readlink(path))
        elif path.is_file():
            yield name, path
        elif path.is_dir():
            yield name, 'directory'
        else:
            raise ValueError(f'unexpected output type: {path}')


def trace_actions(path):
    if not (path / 'complete').is_file():
        return None
    actions = sorted((p for p in path.iterdir() if p.is_dir()), key=lambda p: int(p.name))
    return actions if actions and [a.name for a in actions] == [str(i) for i in range(len(actions))] else None


def stage_cases(side, case_paths):
    cases = [shutil.copytree(path, side.cwd / path.parent.name / path.name, symlinks=True)
             for path in case_paths]
    pin_times(side.cwd)
    receipts = side.runtime / 'receipts'
    receipts.mkdir()
    return cases, receipts


def check_observer(case_paths, jobs, *, reference=None, inventory=False, candidate_inputs=None):
    """Opt-in Linux check capture for collect()."""
    sys.path.insert(0, str(ROOT / 'tools/gate'))
    try:
        import case_watch
        import check_trace
    finally:
        sys.path.pop(0)
    if inventory != (reference is None):
        raise ValueError('choose reference-guided parity or standalone inventory')
    if jobs < 1 or len({p.name for p in case_paths}) != len(case_paths):
        raise ValueError('need positive jobs and unique case names')

    def observe(side):
        for path in case_paths:
            require_local_links(path)
        cases, receipts = stage_cases(side, sorted(case_paths, key=lambda p: p.name))
        slots = {case: i for i, case in enumerate(cases)}
        env = side.env | (candidate_inputs or {})

        def run(case, watchdog):
            work = side.runtime / 'tmpdir/cases' / f'cases-{slots[case]}' / 'tmp'
            (watchdog / 'active').symlink_to(work / 'active')
            return check_trace.worker(case, work, side.exe, env, receipts, reference, inventory, deadline)

        start = int(time.time())
        deadline = time.monotonic() + 3600
        statuses, skips = {}, {}
        for case, result in case_watch.guarded(jobs, cases, run):
            if result is None:
                statuses[case.name] = 'fail'
            elif reason := result[0]:
                statuses[case.name] = 'not-run'
                skips[case.name] = reason
            else:
                statuses[case.name] = 'pass'
        failed = [c.name for c in cases if statuses.get(c.name) not in ('pass', 'not-run')]
        if failed:
            raise ValueError(f'incomplete check capture: {failed}')
        (receipts / 'summary.json').write_text(json.dumps([statuses, skips, [start, int(time.time())]]))
    return observe


def queue(kind, shared):
    if shared:
        return [ROOT / 'tools/heavy.sh', kind, '--']
    if kind == 'cases' and sys.platform == 'linux':
        return ['systemd-run', '--user', '--scope', '--quiet', '--expand-environment=no', '-p', 'Delegate=yes', '--']
    return []
