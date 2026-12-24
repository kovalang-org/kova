"""Raw check-only command traces. A compiler failure is data, not a snapshot verdict."""

from functools import cached_property
import json
import os
from pathlib import Path
import shutil
import signal
import time

import case_files
import case_program as program
import run_cases


def fixture_copy(case, dest):
    # Like the scoring runner, create regular files under the comparison umask,
    # preserving pinned mtimes even for dereferenced source links. A file that
    # the copy adds, as those of a stand-in for std, has no time to preserve.
    run_cases.copy_case(case, dest)
    for path in dest.rglob('*'):
        if not path.is_symlink() and path.is_file():
            path.chmod(0o644)
            source = case / path.relative_to(dest)
            stamp = source.stat().st_mtime_ns if source.exists() else 0
            os.utime(path, ns=(stamp, stamp))
    return dest


def snapshot_tree(source, dest):
    # Trace directories are created under the comparison umask. Only files
    # carry source permissions, and links are recorded without following them.
    dest.mkdir()
    for path in source.iterdir():
        target = dest / path.name
        if path.is_symlink():
            target.symlink_to(os.readlink(path))
        elif path.is_dir():
            snapshot_tree(path, target)
        elif path.is_file():
            shutil.copy(path, target)
        else:
            raise ValueError(f'unexpected output type: {path}')


class Trace(run_cases.Case):
    @cached_property
    def copy(self):
        return fixture_copy(self.case, self.work / 'dev-copy' / self.name)

    def emit(self, label, argv, cwd=None, extra=None):
        action = self.root / str(self.count)
        action.mkdir()
        self.count += 1
        (action / 'label').write_text(label)
        (action / 'argv').write_text(json.dumps(['<kova>', *argv], separators=(',', ':')))
        if argv[0] != 'check':
            (action / 'skip').write_text('candidate lacks command')
            # Build fixtures snapshot products and source state even after a skip.
            if argv[0] == 'build':
                (action / 'files').mkdir()
                self.snapshot(action, self.cwd)
            return
        env = self.env | (extra or {})
        if self.inventory:
            env['KOVA_SELFHOST_INVENTORY'] = '/dev/stderr'
        (self.work / 'active').write_text(label)
        code, out, err = program.command([self.kova, *argv], cwd, env)
        # Linux real-time signals are numeric in the trace, including both endpoints.
        if code <= -32:
            status = f'signal {-code}'
        else:
            status = str(code) if code >= 0 else signal.Signals(-code).name
        (action / 'exit').write_text(status)
        (action / 'stdout').write_bytes(out)
        (action / 'stderr').write_bytes(err)
        self.snapshot(action, cwd)

    def snapshot(self, action, cwd):
        snapshot_tree(cwd, action / 'workspace')
        scratch = Path(self.env['TMPDIR'])
        if scratch.is_symlink():
            raise ValueError('program replaced its temporary directory with a link')
        snapshot_tree(scratch, action / 'scratch')

    def variant(self, line):
        kind, flags, env, _ = run_cases.variant(line)
        target = [] if any(not f.startswith('-') for f in flags) else [self.target]
        if kind == 'check':
            self.emit(line, ['check', *self.release([]), *flags, *target], self.copy, env)
        elif kind == 'build':
            paths = [f for f in flags if not f.startswith('-')]
            source = os.path.join(self.cwd, paths[-1] if paths else self.target)
            options = [f for f in flags if f.startswith('-')]
            self.emit(line, ['build', '--out-dir=.', *self.release([]), *options, source])
        else:
            release = [] if kind == 'dev' else self.release(flags)
            self.emit(line, ['test', *release, *self.internals, *flags, *target])

    def skipped_runs(self):
        # Keep the slots and literal labels of applicable commands. No program
        # runs, but run_lines still establishes the fixture's cwd links.
        for line in self.run_lines():
            flags, args = program.run_args(line)
            while args and program.variable(args[0]):
                args.pop(0)
            args = [program.plain(a).replace('$TMPDIR', self.env['TMPDIR']) for a in args]
            while args[-3:-1] in (['&', 'kill'], ['&', 'tty']):
                del args[-3:]
            if args[-4:-1] == ['|', 'head', '-n']:
                del args[-4:]
            elif args[-2:-1] == ['>']:
                if args[-1] != '/dev/full':
                    path = Path(args[-1]).resolve()
                    if not path.is_relative_to(self.env['TMPDIR']):
                        raise ValueError(f'run redirect outside scratch: {line}')
                    with path.open('ab'):
                        pass
                del args[-2:]
            if args[-2:-1] == ['<']:
                del args[-2:]
            argv = ['run', *self.release(flags), '--internal-report-run-fault', *flags, self.target]
            self.emit(line, argv + (['--', *args[1:]] if len(args) > 1 else []))
        for flag in run_cases.hosts(self.case):
            source = str((self.cwd / self.target).resolve(strict=True))
            self.emit('host' if flag == '--sanitize' else flag, ['build', '--out-dir=.', '--release', flag, source])

    def capture(self, root, reference, inventory):
        self.root, self.count, self.inventory = root, 0, inventory
        root.mkdir()
        self.emit('test_default', ['test', *self.release([]), *self.internals, '--fixes', self.target])
        if reference is None:
            # In a standalone inventory the skipped default test did not pass.
            eligible = b'0'
            (root / 'run-eligible').write_bytes(eligible)
        else:
            eligible = (reference / self.name / 'run-eligible').read_bytes()
            if eligible not in (b'0', b'1'):
                raise ValueError('invalid reference default-test decision')
        for line in program.lines(self.case / 'tests.txt'):
            self.variant(line)
        if eligible == b'1':
            self.skipped_runs()
        fresh = fixture_copy(self.case, self.work / self.name)
        if not self.dev and not self.internals:
            self.emit('default check', ['check', '--release', self.target], fresh)
        if self.dev or self.name.startswith('fmt_'):
            for _ in range(2):
                self.emit('format check', ['check', self.target], fresh)
        else:
            self.emit('format probe', ['check', '--internal-format-probe', self.target], fresh)
        (root / 'complete').write_text(str(self.count))


def worker(case, work, kova, env, receipts, reference, inventory, deadline):
    # The per-case watchdog drains the group even if the comparison-wide timer
    # kills this fork during a command. No timers carry over to exec'd children.
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError('command comparison deadline expired')
    signal.signal(signal.SIGALRM, signal.SIG_DFL)
    signal.setitimer(signal.ITIMER_REAL, remaining)
    os.environ.clear()
    os.environ.update(env)
    os.umask(0o022)
    os.chdir(case.parents[1])
    work.mkdir(parents=True)
    cc = env.get('CC', '').split() or ['cc']
    if reason := case_files.missing(case, work, cc):
        return f'{reason}, which its `needs.txt` names; expected.txt kept'
    setup = case_files.environment(case, work, cc)
    scratch = work / 'program'
    scratch.mkdir(mode=0o700)
    setup['TMPDIR'] = str(scratch)
    Trace(kova, case, work, setup, []).capture(receipts / case.name, reference, inventory)
