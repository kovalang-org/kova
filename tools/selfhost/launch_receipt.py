#!/usr/bin/env python3
"""Compare how the Kova port and a Zig-built install start programs, as commands see it.

  launch_receipt.py KOVA OUT [--only NAME ...]
  launch_receipt.py --host linux-arm64|macos [--at REF] [--only NAME ...]

KOVA is a Zig-built host install's `bin/kova`. The receipt builds the port's launcher,
compiler/tests/launch_slice, the hosted helper compiler/tests/hosted_load and tools/selfhost/launch_probe with
KOVA in OUT (which must be new). The probe
writes what it found as it started, before its runtime changed any of it: its arguments, its open descriptors,
their kinds and close-on-exec flags, its ignored, handled and blocked signals, its core and open-file limits,
its parent-death signal (Linux), whether it leads its own process group and its `KOVA_`/`PROBE_` environment.

Each row runs a command twice, once with KOVA and once with the port, under the same setup (descriptors
opened or closed, signals ignored or blocked, environment, a signal sent while it runs), and compares the
exit status, standard output and standard error byte for byte, and that the temporary directory is left
empty. `run` rows compare `KOVA run` of the probe with the slice's `run` of the probe KOVA built, the
written start: the launch state, the relay's re-exec, the status and the signal scope. `relay`, `qemu`,
`guard` and `helper` rows give both binaries the same internal command line: the relay's restore and its
failures, qemu-user's relay, the macOS parent guard and the hosted helper's checks. A row that can't run on
this host is skipped, with why. OUT/rows.tsv has one line per row; the last line printed is the count of
expected, matched, unmatched and skipped rows, and the exit status is 1 where any row is unmatched.

The second form runs the first on the arm64 Linux VM or the Mac through remote_run.py, at REF's commit
(default HEAD), with a ReleaseFast install built there, and prints what it printed.
"""

import argparse
import os
from pathlib import Path
import platform
import resource
import shutil
import signal
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
LINUX = platform.system() == 'Linux'
MACOS = platform.system() == 'Darwin'
QEMU_RELAYS = LINUX and platform.machine() in ('x86_64', 'aarch64')
TIMEOUT = 60
# macOS's default open-file soft limit.
OPEN_FILES = 256


def stash():
    arch = {'x86_64': 'x86_64', 'AMD64': 'x86_64', 'aarch64': 'arm64', 'arm64': 'arm64'}[platform.machine()]
    return ROOT / 'vendor/kstash' / (f'linux-{arch}' if LINUX else f'macos-{arch}')


def build(kova, package, out):
    """`kova build` of a copy of `package` (a development build rewrites unformatted files) into `out`."""
    prefix = Path(kova).resolve().parents[1]
    env = dict(os.environ)
    env['CC'] = ' '.join((os.environ.get('CC', 'cc'), f'-L{prefix / "lib"}', f'-L{stash()}'))
    env['CPATH'] = os.pathsep.join(filter(None, (str(prefix / 'include'), str(stash()), os.environ.get('CPATH'))))
    subprocess.run([kova, 'build', f'--out-dir={out}', str(package)], check=True, env=env, stdout=subprocess.DEVNULL)


class Row:
    """One command's setup: `ignore` and `block` signals, `close` standard streams, `fds` opened at those
    numbers (close-on-exec where negative), `env` added, `send` a signal once the probe is paused
    (`('pid', sig)` to the command, `('group', sig)` to its group)."""

    def __init__(self, name, kind, args, ignore=(), block=(), close=(), fds=(), env=None, send=None, skip=None):
        self.name, self.kind, self.args = name, kind, list(args)
        self.ignore, self.block, self.close, self.fds = ignore, block, close, fds
        self.env, self.send, self.skip = env or {}, send, skip

    def setup(self):
        # An open-file soft limit below the one a Kova program's start-up raises it to on macOS, on every
        # host, so a launcher that doesn't put the launch-time limit back shows in the probe's `nofile`.
        _, hard = resource.getrlimit(resource.RLIMIT_NOFILE)
        resource.setrlimit(resource.RLIMIT_NOFILE, (min(OPEN_FILES, hard), hard))
        for sig in self.ignore:
            signal.signal(sig, signal.SIG_IGN)
        if self.block:
            signal.pthread_sigmask(signal.SIG_BLOCK, set(self.block))
        for fd in self.fds:
            opened = os.open('/dev/null', os.O_RDONLY)
            os.dup2(opened, abs(fd), inheritable=fd > 0)
            os.close(opened)
        for fd in self.close:
            os.close(fd)


def run(argv, row, cwd, tmp):
    env = dict(os.environ, TMPDIR=str(tmp), **row.env)
    child = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, close_fds=False, preexec_fn=row.setup,
                             start_new_session=row.send is not None)
    if row.send is not None:
        # Wait for the probe to pause, then send.
        seen = b''
        while b'pausing\n' not in seen:
            line = child.stdout.readline()
            if not line:
                break
            seen += line
        to, sig = row.send
        if to == 'pid':
            os.kill(child.pid, sig)
        else:
            os.killpg(child.pid, sig)
        out, err = child.communicate(timeout=TIMEOUT)
        out = seen + out
    else:
        out, err = child.communicate(timeout=TIMEOUT)
    left = sorted(p.name for p in tmp.iterdir())
    shutil.rmtree(tmp)
    tmp.mkdir()
    return child.returncode, out, err, left


F_ADD_SEALS, F_SEAL_SEAL, F_SEAL_SHRINK, F_SEAL_GROW, F_SEAL_WRITE = 1033, 1, 2, 4, 8


def helper_file(data, seals):
    """A file the helper is given, inheritable: on Linux a memory file with `seals` (None: unsealable), on
    macOS an unlinked file."""
    import fcntl
    import tempfile
    if LINUX:
        fd = os.memfd_create('kova-receipt', 0 if seals is None else os.MFD_ALLOW_SEALING)
        os.write(fd, data)
        if seals:
            fcntl.fcntl(fd, F_ADD_SEALS, seals)
    else:
        f = tempfile.TemporaryFile()
        f.write(data)
        f.flush()
        fd = os.dup(f.fileno())
        f.close()
    os.set_inheritable(fd, True)
    return fd


IMAGE_SEALS = F_SEAL_SEAL | F_SEAL_SHRINK | F_SEAL_GROW | F_SEAL_WRITE
REPORT_SEALS = F_SEAL_SEAL | F_SEAL_SHRINK | F_SEAL_GROW
REPORT = b'\0' * (1 if LINUX else 16)


class Helper:
    """A hosted helper's command line: its image's bytes and seals, its report's, and the words after the
    flag, where `{image}`, `{report}` and `{runtime}` stand for the files' descriptors."""

    def __init__(self, name, words, image=b'', report=REPORT, image_seals=IMAGE_SEALS, report_seals=REPORT_SEALS,
                 argv0='kova:exec-helper'):
        self.name, self.kind, self.words, self.argv0, self.skip = name, 'helper', words, argv0, None
        self.image, self.report, self.image_seals, self.report_seals = image, report, image_seals, report_seals

    def run(self, binary, cwd):
        image = helper_file(self.image, self.image_seals)
        report = helper_file(self.report, self.report_seals)
        runtime = helper_file(b'', None)
        try:
            words = [w.format(image=image, report=report, runtime=runtime) for w in self.words]
            child = subprocess.run([self.argv0, '--internal-native-helper', *words], executable=binary, cwd=cwd,
                                   stdin=subprocess.DEVNULL, capture_output=True, close_fds=False, timeout=TIMEOUT)
            return child.returncode, child.stdout, child.stderr, os.pread(report, 1, 0)
        finally:
            for fd in (image, report, runtime):
                os.close(fd)


class GuardedRelay:
    """The relay holding a lifeline through a guard pipe of this process's (macOS): what the probe found,
    and what reached the pipe, the record's length and whether it names this process as its parent."""

    def __init__(self, name, exe):
        self.name, self.kind, self.exe = name, 'guarded', exe
        self.skip = None if MACOS else 'a guard pipe is macOS\'s lifeline'

    def run(self, binary, cwd):
        import struct
        read, write = os.pipe()
        os.set_inheritable(write, True)
        try:
            child = subprocess.run([binary, '--internal-exec-file', '0', f'{os.getpid()}:{write}', self.exe, 'probe'],
                                   cwd=cwd, stdin=subprocess.DEVNULL, capture_output=True, close_fds=False,
                                   timeout=TIMEOUT)
            os.close(write)
            write = -1
            record = b''
            while chunk := os.read(read, 64):
                record += chunk
            parent = struct.unpack('<Qii', record)[2] if len(record) == 16 else None
            return child.returncode, child.stdout, child.stderr, (len(record), parent == os.getpid())
        finally:
            os.close(read)
            if write != -1:
                os.close(write)


def rows(exe):
    usr1 = signal.SIGUSR1
    run_rows = [
        Row('run-exit-0', 'run', ['exit', '0']),
        Row('run-exit-3', 'run', ['exit', '3']),
        Row('run-arguments', 'run', ['exit', '0', 'a b', '', '--x']),
        Row('run-signal-term', 'run', ['signal', '15']),
        Row('run-signal-segv', 'run', ['signal', '11']),
        Row('run-ignored-signals', 'run', ['exit', '0'],
            ignore=(signal.SIGPIPE, signal.SIGCHLD, signal.SIGIO, signal.SIGINT, signal.SIGHUP)),
        Row('run-blocked-signal', 'run', ['exit', '0'], block=(usr1,)),
        Row('run-inherited-fds', 'run', ['exit', '0'], fds=(5, 9, -7)),
        Row('run-closed-stdin', 'run', ['exit', '0'], close=(0,)),
        Row('run-closed-stdout', 'run', ['exit', '4'], close=(1,)),
        Row('run-closed-stderr', 'run', ['exit', '0'], close=(2,)),
        Row('run-closed-stdio-fds', 'run', ['exit', '0'], close=(0, 2), fds=(20,)),
        Row('run-recorder-env', 'run', ['exit', '0'],
            env={'KOVA_INTERNAL_RESULT_HASHES': '1', 'KOVA_INTERNAL_MIR_KERNEL': 'x', 'KOVA_CACHE_MIB': '8',
                 'PROBE_KEPT': 'yes'}),
        Row('run-term-forwarded', 'run', ['pause'], send=('pid', signal.SIGTERM)),
        Row('run-hup-forwarded', 'run', ['pause'], send=('pid', signal.SIGHUP)),
        Row('run-int-group', 'run', ['pause'], send=('group', signal.SIGINT)),
        Row('run-quit-group', 'run', ['pause'], send=('group', signal.SIGQUIT)),
        Row('run-int-ignored', 'run', ['pause'], ignore=(signal.SIGINT,), send=('group', signal.SIGTERM)),
    ]
    me = os.getpid()
    relay = [
        Row('relay-plain', 'relay', ['0', '-', exe, 'probe', 'exit', '2']),
        Row('relay-kept-fds', 'relay', ['0,5,9', '-', exe, 'probe'], fds=(5, 6, 9, 12)),
        Row('relay-mask', 'relay', ['7', '-', exe, 'probe']),
        Row('relay-lifeline', 'relay', ['0', f'{me}:-1', exe, 'probe'],
            skip=None if LINUX else 'a macOS lifeline needs a guard pipe'),
        GuardedRelay('relay-lifeline-guard', exe),
        Row('relay-lifeline-gone', 'relay', ['0', '1:-1', exe, 'probe']),
        Row('relay-lifeline-word', 'relay', ['0', 'abc', exe, 'probe']),
        Row('relay-lifeline-character', 'relay', ['0', '1:x', exe, 'probe']),
        Row('relay-lifeline-overflow', 'relay', ['0', '99999999999:1', exe, 'probe']),
        Row('relay-bad-mask', 'relay', ['8', '-', exe, 'probe']),
        Row('relay-bad-spec', 'relay', ['0,x', '-', exe, 'probe']),
        Row('relay-low-fd', 'relay', ['0,2', '-', exe, 'probe']),
        Row('relay-unordered', 'relay', ['0,9,5', '-', exe, 'probe'], fds=(5, 9)),
        Row('relay-short', 'relay', ['0', '-', exe]),
        Row('relay-missing', 'relay', ['0', '-', '/nonexistent/program', 'x']),
        Row('relay-directory', 'relay', ['0', '-', '/', 'x']),
        Row('relay-not-executable', 'relay', ['0', '-', str(ROOT / 'tools/selfhost/launch_receipt.py'), 'x']),
    ]
    qemu_skip = None if QEMU_RELAYS else 'qemu-user relays only on x86-64 and arm64 Linux'
    qemu = [
        Row('qemu-short', 'qemu', [], skip=qemu_skip),
        Row('qemu-path', 'qemu', [exe, 'exit', '0'], skip=qemu_skip),
        Row('qemu-missing', 'qemu', ['/nonexistent/qemu'], skip=qemu_skip),
        Row('qemu-not-found', 'qemu', ['kova-no-such-program'], skip=qemu_skip),
        Row('qemu-core-limit', 'qemu', ['sh', '-c', 'ulimit -c 5 2>/dev/null; echo $?; ulimit -c'], skip=qemu_skip),
    ]
    guard = [
        Row('guard-short', 'guard', ['1']),
        Row('guard-bad', 'guard', ['x', '3']),
    ]
    bad_report = REPORT + b'\0' if LINUX else REPORT[:8]
    helper = [
        Helper('helper-argv0', ['0', '{image}', '{report}'], argv0='kova'),
        Helper('helper-count', ['0', '{image}']),
        Helper('helper-low-fd', ['0', '2', '{report}']),
        Helper('helper-bad-fd', ['0', 'x', '{report}']),
        Helper('helper-same-fd', ['0', '{image}', '{image}']),
        Helper('helper-runtime-same', ['0', '{image}', '{report}', '{image}']),
        Helper('helper-runtime-bad', ['0', '{image}', '{report}', '-1']),
        Helper('helper-bad-report', ['0', '{image}', '{report}'], report=bad_report),
        Helper('helper-unsealed-report', ['0', '{image}', '{report}'], report_seals=None),
        Helper('helper-empty-image', ['0', '{image}', '{report}']),
        Helper('helper-garbage-image', ['0', '{image}', '{report}'], image=b'KOVALA\n\0garbage'),
        Helper('helper-wrong-magic', ['0', '{image}', '{report}'], image=bytes(64)),
        Helper('helper-garbage-runtime', ['0', '{image}', '{report}', '{runtime}'], image=b'KOVALA\n\0\0'),
    ]
    valid = Helper('helper-valid-request', ['0', '{image}', '{report}'])
    valid.skip = ('loading and entering a request that passes the checks is compiler/tests/hosted_load\'s receipt, '
                  'which sends the requests the installed compiler builds')
    helper.append(valid)
    if LINUX:
        helper.append(Helper('helper-unsealed-image', ['0', '{image}', '{report}'], image=b'KOVALA\n\0',
                             image_seals=None))
    return run_rows + relay + qemu + guard + helper


def argv_of(row, binary, exe, zig):
    if row.kind == 'run':
        return [binary, 'run', '.', '--', *row.args] if zig else [binary, 'run', exe, 'launch_probe', *row.args]
    flag = {'relay': '--internal-exec-file', 'qemu': '--internal-exec-qemu',
            'guard': '--internal-parent-guard'}[row.kind]
    return [binary, flag, *row.args]


def receipt(kova, out, only):
    out.mkdir(parents=True)
    shutil.copytree(ROOT / 'compiler', out / 'compiler', ignore=shutil.ignore_patterns('kova-out'))
    shutil.copytree(HERE / 'launch_probe', out / 'probe', ignore=shutil.ignore_patterns('kova-out'))
    build(kova, out / 'compiler/tests/launch_slice', out / 'slice')
    build(kova, out / 'compiler/tests/hosted_load', out / 'hosted')
    build(kova, out / 'probe', out / 'probe-bin')
    slice_bin, exe = str(out / 'slice/launch_slice'), str(out / 'probe-bin/launch_probe')
    tmp = out / 'tmp'
    tmp.mkdir()
    counts = {'matched': 0, 'unmatched': 0, 'skipped': 0}
    lines = []
    for row in rows(exe):
        if only and row.name not in only:
            continue
        if row.skip:
            counts['skipped'] += 1
            lines.append(f'{row.name}\tskipped\t{row.skip}')
            print(lines[-1], flush=True)
            continue
        if row.kind in ('helper', 'guarded'):
            binary = str(out / 'hosted/hosted_load') if row.kind == 'helper' else slice_bin
            zig, port = row.run(kova, out / 'probe'), row.run(binary, out / 'probe')
        else:
            zig = run(argv_of(row, kova, exe, True), row, out / 'probe', tmp)
            port = run(argv_of(row, slice_bin, exe, False), row, out / 'probe', tmp)
        if zig == port:
            counts['matched'] += 1
            lines.append(f'{row.name}\tmatched\tstatus {zig[0]}')
        else:
            counts['unmatched'] += 1
            why = []
            for what, a, b in zip(('status', 'stdout', 'stderr', {'helper': 'report', 'guarded': 'guard record'}.get(row.kind, 'temp')), zig, port):
                if a != b:
                    why.append(f'{what}: zig {a!r} port {b!r}')
            lines.append(f'{row.name}\tunmatched\t' + '; '.join(why))
        print(lines[-1], flush=True)
    (out / 'rows.tsv').write_text(''.join(line + '\n' for line in lines))
    expected = sum(counts.values())
    print(f'launch_receipt: {platform.system()} {platform.machine()}: {expected} expected, {counts["matched"]} matched, '
          f'{counts["unmatched"]} unmatched, {counts["skipped"]} skipped')
    return 1 if counts['unmatched'] else 0


def remote(host, ref, only):
    scratch = 'kova-out/launch-receipt'  # inside the run's fresh checkout, which the next run replaces
    command = ('zig build install -Doptimize=ReleaseFast --summary none && python3 -B tools/selfhost/launch_receipt.py '
               f'zig-out/bin/kova {scratch}' + (' --only ' + ' '.join(only) if only else ''))
    run_args = [sys.executable, str(ROOT / 'tools/remote_run.py'), '--host', host, '--no-build',
                *(['--at', ref] if ref else []), '--', 'sh', '-c', command]
    return subprocess.run(run_args, cwd=ROOT).returncode


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('paths', nargs='*', type=Path, help='KOVA OUT; none with --host')
    parser.add_argument('--host', choices=('linux-arm64', 'macos'))
    parser.add_argument('--at', help='the commit to run at on another host (default HEAD)')
    parser.add_argument('--only', nargs='+', help='rows to run')
    args = parser.parse_args()
    if args.host:
        if args.paths:
            parser.error('--host takes no KOVA OUT')
        return remote(args.host, args.at, args.only)
    if len(args.paths) != 2:
        parser.error('KOVA OUT required')
    kova, out = args.paths
    if out.exists():
        parser.error(f'{out} exists')
    return receipt(str(kova.resolve()), out.resolve(), args.only)


if __name__ == '__main__':
    sys.exit(main())
