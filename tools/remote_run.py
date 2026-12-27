#!/usr/bin/env python3
"""Run a command on a commit at a remote build host: macOS on an Apple-silicon Mac, or the arm64 Linux VM on it.

  tools/remote_run.py [--host linux-arm64|linux-arm64-16k|macos] [--at REF] [--no-build|--cross] [--first] -- COMMAND [ARG...]
  tools/remote_run.py [--host ...] --exec FILE [ARG...]
  tools/remote_run.py setup

KOVA_REMOTE_HOST is the Mac's ssh destination (non-interactive login; nothing there needs sudo). A run pushes
REF's commit (default HEAD; uncommitted changes stay behind) to ~/kova.git on the Mac, checks it out fresh in
the host's run directory, builds its development compiler with tools/dev_compiler.py as kova-out/compiler/bin/kova
(unless --no-build), then runs COMMAND in the checkout, streaming its output, and exits with its status, or the
build's when the build fails; a commit without that tool is refused (exit 75) unless --no-build is given. On the Mac, the build and
COMMAND see the environment of a login shell of the user's, as in their terminal: the Mac side starts in one and
keeps what it had before python3 started, not what Apple's python3 (an xcrun shim) adds, as SDKROOT; then
Lima and, where macOS's own python3 is older than the 3.11 the repository's tools need, the newest
Homebrew one go first on the PATH. Nothing here needs Zig. A host that has one, for the benchmarks' Zig
lanes, keeps it: on the Mac, a ~/opt/zig-* goes last on the PATH. The default host is
linux-arm64. Pushes don't wait: each run pushes to a ref of its own, so runs from any checkout, of one commit or
several, never fail each other's. Ending the caller ends the run. Exit 75 with "not run: ..." when
KOVA_REMOTE_HOST is unset, the Mac is unreachable, the VM won't start or the connection drops: never a pass.

For probes that link for the other system, --cross builds its archives from the same commit in a fresh checkout.
The Mac receives the Linux kits; the VM receives the Darwin archives. Both check the same artifacts as in CI.

One physical Mac runs both hosts, so a COMMAND run, on either, is heavy: one at a time on the Mac (heavy.lock
there), whatever its host; a second caller waits and says for whom. A COMMAND is arbitrary and the build before
it compiles the compiler, so none is judged light; --exec and its one prebuilt program are. --first queues ahead
of every waiting run without it, never ahead of a running one: the committed test tiers' lanes pass it, so other
runs can delay one by at most the run in progress. The VM runs only while it is used: a COMMAND run on it stops
it at the end, as Virtualization.framework never gives back memory the guest touched; the next run boots it.

--exec runs FILE, a program built here for the host (as `kova build --target=linux-arm64` writes), with
the ARGs: the file goes over the connection, under ~/kova-runs/exec/ there; no commit is pushed and nothing is
built. Its standard input is empty. Absolute arguments naming absent files beside FILE are outputs:
the program gets fresh paths there, and files it writes come back even on a nonzero exit.
As a prefix, KOVA_INTERNAL_RUNNER="tools/remote_run.py --exec" makes
`kova run --target=linux-arm64` run the program there.

linux-arm64 and linux-arm64-16k are one VM (remote_run_vm.yaml next to this file) that boots Fedora's 4 KiB
or 16 KiB-page kernel; a run that needs the other page size restarts the VM first, so every use of the VM, --exec
included, also takes linux.lock.

setup installs what is missing, idempotently: Lima under ~/opt on the Mac, the bare repository, the
VM, and in it the C libraries the cases link (VM_PACKAGES). On the Mac, ~/kova-runs/ holds the locks,
and the macOS checkout; in the VM, ~/kova.git borrows the Mac's objects through a read-only mount
and ~/kova-runs/ holds the checkout. The bootstrap seed is fetched on a host's first build.

The same file runs on the Mac and in the VM, sent over ssh, so it stays Python 3.9 compatible.
"""

import base64
from contextlib import ExitStack
import fcntl
import hashlib
import os
from pathlib import Path
import resource
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

if 'S' not in globals():  # The remote side receives both files as one script.
    from executable import copy_executable

LIMA = '2.3.1'
LIMA_SHA256 = '79d2b6c357cfd1c4a93ead440d7f545c5b5e159d1c2090c4a2b418cfa4198bc1'
VM = 'kova-arm64'
BUILDER = 'tools/dev_compiler.py'
# The C libraries cases link (their needs.txt headers), installed in the VM by setup beside what its provisioning
# installs: kept here, not in remote_run_vm.yaml, so a VM made before a library was added gets it without a rebuild.
# Each is what a package provides, as Fedora's zlib-ng-compat-devel provides zlib-devel.
VM_PACKAGES = ['zlib-devel', 'sqlite-devel']
PAGE_SIZES = {'linux-arm64': 4096, 'linux-arm64-16k': 16384}
HOSTS = ['linux-arm64', 'linux-arm64-16k', 'macos']
NOT_RUN = 75
LOGIN_ENV = 'KOVA_REMOTE_LOGIN_ENV'
# Runs this file's text, passed as the first argument, as the main module on the other side.
BOOT = 'import sys;S=sys.argv.pop(1);exec(S)'
SSH = ['ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=15', '-o', 'ServerAliveInterval=30',
       '-o', 'ServerAliveCountMax=4']


def say(message):
    print('remote_run: ' + message, file=sys.stderr, flush=True)


class NotRun(Exception):
    pass


# The caller's side.

def usage():
    say('usage: tools/remote_run.py [--host ' + '|'.join(HOSTS) + '] [--at REF] [--no-build|--cross] [--first] -- COMMAND [ARG...]'
        ' | tools/remote_run.py [--host HOST] --exec FILE [ARG...] | tools/remote_run.py setup')
    return 2


def cross_artifact(repo, sha, darwin=False):
    """Build on the producing host, with its current toolchain and only committed sources."""
    with cleanup, tempfile.TemporaryDirectory() as tmp:
        src = Path(tmp, 'src')
        must(['git', 'clone', '--quiet', '--shared', '--no-checkout', str(repo), str(src)], 'clone for cross build')
        must(['git', 'checkout', '--quiet', '--detach', sha], 'checkout for cross build', cwd=src)
        if darwin:
            output = Path(tmp, 'darwin')
            command = ['python3', '-B', 'tools/build_darwin.py', output]
        else:
            from shared_host import SHARED_HOST
            queue = [src / 'tools/heavy.sh', 'build', '--'] if SHARED_HOST else []
            output = Path(tmp, 'kits.tar.gz')
            command = [*queue, sys.executable, '-B', 'tools/release/linux_kits.py', output]
        # A failed build fails the lane; exit 75 would mean the host was unreachable.
        with tempfile.TemporaryFile(mode='w+') as digest:
            if timed(output.name, command, cwd=src, stdout=digest):
                raise SystemExit('remote_run: cross build failed')
            digest.seek(0)
            expected = digest.read().strip()
            if len(expected) != 64:
                raise SystemExit('remote_run: expected the cross build to print its SHA-256')
        archive = shutil.make_archive(str(output), 'gztar', output) if darwin else output
        return Path(archive).read_bytes(), expected


def caller(argv):
    cross = False
    host, ref, build, first, payload = 'linux-arm64', None, True, False, None
    if argv != ['setup']:
        while argv and argv[0] not in ('--', '--exec'):
            if argv[0] == '--host' and len(argv) > 1 and argv[1] in HOSTS:
                host, argv = argv[1], argv[2:]
            elif argv[0] == '--at' and len(argv) > 1:
                ref, argv = argv[1], argv[2:]
            elif argv[0] == '--no-build':
                build, argv = False, argv[1:]
            elif argv[0] == '--cross':
                cross, argv = True, argv[1:]
            elif argv[0] == '--first':
                first, argv = True, argv[1:]
            else:
                return usage()
        if len(argv) < 2 or (cross and (not build or argv[0] == '--exec')):
            return usage()
        if argv[0] == '--exec':
            with open(argv[1], 'rb') as f:
                payload = f.read()
        else:
            sha = git('rev-parse', '--verify', '--quiet', (ref or 'HEAD') + '^{commit}')
            if not sha:
                say(f'no commit {ref}')
                return 2
    dest = os.environ.get('KOVA_REMOTE_HOST')
    if not dest:
        raise NotRun('Mac unreachable: set KOVA_REMOTE_HOST to its ssh destination')
    if subprocess.run(SSH + [dest, 'true'], stdin=subprocess.DEVNULL).returncode != 0:
        raise NotRun(f'Mac unreachable (ssh {dest} failed)')
    here = Path(__file__).resolve()
    outputs = ()
    if argv == ['setup']:
        args = ['@setup', (here.parent / 'remote_run_vm.yaml').read_text()]
    elif payload is not None:
        program = Path(argv[1]).absolute()
        outputs = [arg for arg in dict.fromkeys(argv[2:])
                   if Path(arg).parent == program.parent and not os.path.lexists(arg)]
        args = ['@mac-exec', host, program.name, str(len(outputs)), *outputs, *argv[2:]]
    else:
        if (ref is None or (cross and ref == 'HEAD')) and git('status', '--porcelain'):
            say(f'running commit {sha[:12]}; uncommitted changes are not included')
        digest = 'darwin' if cross else ''
        if cross and host == 'macos':
            payload, digest = cross_artifact('.', sha)
        # A ref per run, which nothing else creates or moves: two runs pushing at once, of the same commit or
        # not, never meet on a ref (a shared one fails the push that loses the race to update it).
        run_ref = f'refs/runs/{sha}-{os.urandom(6).hex()}'
        refs = [f'{sha}:{run_ref}']
        if subprocess.run(['git', 'show-ref', '--verify', '--quiet', 'refs/heads/main']).returncode == 0:
            # Keeps the next push incremental. Best effort: a concurrent push moving it first rejects this
            # update alone, and leaves it as good a base.
            refs.append('+refs/heads/main:refs/heads/main')
        # The Mac is ours: work in progress goes there as it is, past the hook that keeps it off public remotes.
        push = subprocess.run(['git', 'push', '--porcelain', '--no-verify', f'{dest}:kova.git', *refs],
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                              env=dict(os.environ, GIT_SSH_COMMAND=shlex.join(SSH)))
        if not pushed(push.stdout, run_ref):
            sys.stderr.write(push.stdout + push.stderr)
            raise NotRun(f'push to {dest}:kova.git failed (missing? tools/remote_run.py setup)')
        args = ['@mac', host, sha, run_ref, str(int(build)), str(int(first)), digest, *argv[1:]]
    # The user's login shell, its environment recorded for mac_env before python3 starts.
    login = f'{LOGIN_ENV}=$(/usr/bin/env -0 | /usr/bin/base64) exec python3 "$@"'
    source = here.with_name('executable.py').read_text() + '\n' + here.read_text()
    command = 'exec "${SHELL:-/bin/sh}" -l -c ' + shlex.join([login, 'python3', '-c', BOOT, source, *args])
    return relay(SSH + [dest, command], dest, payload, outputs)


def git(*args):
    return subprocess.run(['git', *args], stdout=subprocess.PIPE, text=True).stdout.strip()


def pushed(porcelain, ref):
    """Whether `git push --porcelain`'s output says the remote took ref: a line `FLAG<tab>SRC:DST<tab>SUMMARY`,
    flag `!` for a rejected one."""
    for line in porcelain.splitlines():
        fields = line.split('\t')
        if len(fields) == 3 and fields[1].endswith(':' + ref):
            return fields[0] != '!'
    return False


def relay(argv, where, payload=None, outputs=()):
    """Run ssh with a stdin pipe held open until it ends: its EOF tells the far side the caller is gone.

    A payload goes first on the pipe (`framed`)."""
    child = subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE if outputs else None)
    if payload is not None:
        child.stdin.write(framed(payload))
        child.stdin.flush()
    try:
        if outputs:
            # The host sends one frame per requested path, then the program's raw stdout.
            for path in outputs:
                data = unframe(child.stdout.fileno())
                if data is not None:
                    with open(path, 'xb') as file:
                        file.write(data)
            shutil.copyfileobj(child.stdout, sys.stdout.buffer)
        code = child.wait()
    except KeyboardInterrupt:
        child.terminate()
        child.wait()
        return 130
    if code == 255:
        raise NotRun(f'lost the connection to {where} (or the command exited 255)')
    return code


def framed(payload):
    return str(len(payload)).encode() + b'\n' + payload


def unframe(fd=0):
    """Read one frame without consuming any of the bytes that follow it."""
    header = b''
    while not header.endswith(b'\n'):
        byte = os.read(fd, 1)
        if not byte:
            raise NotRun('missing frame header')
        header += byte
    if header == b'-1\n':  # The program did not create this output.
        return None
    if not header[:-1].isdigit():
        raise NotRun('invalid frame header')
    left, chunks = int(header), []
    while left:
        chunk = os.read(fd, min(left, 1 << 20))
        if not chunk:
            raise NotRun('incomplete frame')
        chunks.append(chunk)
        left -= len(chunk)
    return b''.join(chunks)


# The Mac's and the VM's side.

children = []
guard = threading.Lock()  # orders starting a child against the caller going away
gone = threading.Event()
cleanup = threading.Lock()  # let temporary cross builds unwind before the watcher exits the process
vm_busy = threading.Lock()  # a VM start or stop, which the caller going away lets finish: cut short, it strands the VM


def watch_caller():
    def watch():
        try:
            while os.read(0, 4096):
                pass
        except OSError:
            pass
        with guard:
            gone.set()
        with vm_busy:
            for child in list(children):
                stop(child)
            with cleanup:
                os._exit(NOT_RUN)
    threading.Thread(target=watch, daemon=True).start()


def stop(child):
    for sig, grace in ((signal.SIGTERM, 5), (signal.SIGKILL, None)):
        try:
            os.killpg(child.pid, sig)
            child.wait(grace)
            return
        # EPERM: on macOS, a group whose members have all exited but are not yet reaped (killpg signals no zombie,
        # and having signalled no one fails so, where Linux succeeds), so nothing is left to stop.
        except (ProcessLookupError, PermissionError, subprocess.TimeoutExpired):
            pass


def spawn(argv, quiet=False, feed=None, **kw):
    """Run argv in its own process group, which a caller that goes away kills; quiet captures its output.

    A stdin pipe stays open until the child ends, for a child that watches it as this side does; feed goes
    first on it, framed."""
    out = subprocess.PIPE if quiet else kw.pop('stdout', None)
    with guard:
        if gone.is_set():
            raise NotRun('the caller is gone')
        child = subprocess.Popen(argv, start_new_session=True, stdout=out,
                                 stderr=subprocess.STDOUT if quiet else None,
                                 stdin=kw.pop('stdin', subprocess.DEVNULL), text=True, **kw)
        children.append(child)
    if feed is not None:
        child.stdin.buffer.write(framed(feed))
        child.stdin.flush()
    try:
        output = child.communicate()[0] if quiet else child.wait()
    finally:
        children.remove(child)
    code = child.returncode if child.returncode >= 0 else 128 - child.returncode
    return code, output.strip() if quiet else ''


def must(argv, what, **kw):
    code, output = spawn(argv, quiet=True, **kw)
    if code != 0:
        raise NotRun(f'{what} failed (exit {code}): {output[-2000:]}')
    return output


def timed(label, argv, **kw):
    start, before = time.monotonic(), resource.getrusage(resource.RUSAGE_CHILDREN)
    code, _ = spawn(argv, **kw)
    after = resource.getrusage(resource.RUSAGE_CHILDREN)
    cpu = after.ru_utime + after.ru_stime - before.ru_utime - before.ru_stime
    say(f'{label}: exit {code}, {time.monotonic() - start:.1f} s wall, {cpu:.1f} s CPU')
    return code


def cross_env(work, digest, payload):
    """Lay out the downloaded artifact as the hosted bootstrap expects it."""
    if sys.platform == 'darwin':
        Path(work, 'kits.tar.gz').write_bytes(payload)
        return dict(os.environ, RUNNER_TEMP=work, LINUX_KITS=digest)
    archive = Path(work, 'darwin.tar.gz')
    archive.write_bytes(payload)
    bundle = Path(work, 'darwin')
    shutil.unpack_archive(archive, bundle, filter='data')
    return dict(os.environ, KOVA_REMOTE_DARWIN=str(bundle), DARWIN_MANIFEST=digest)


def checkout_build_run(repo, runs, sha, build, command, digest='', payload=None):
    """A fresh worktree at one fixed path per host."""
    src = runs / 'src'
    git = ['git', '--git-dir=' + str(repo)]
    spawn(git + ['worktree', 'remove', '--force', str(src)], quiet=True)
    shutil.rmtree(src, ignore_errors=True)
    must(git + ['worktree', 'prune'], 'git worktree prune')
    must(git + ['worktree', 'add', '--detach', '--quiet', str(src), sha], 'git worktree add')
    with ExitStack() as stack:
        args, env = [], None
        if digest:
            stack.enter_context(cleanup)
            # Even on disconnect, remove the compiler containing the transferred archives under the host lock.
            stack.callback(subprocess.run, git + ['worktree', 'remove', '--force', str(src)],
                           stdin=subprocess.DEVNULL, check=True)
            env = cross_env(stack.enter_context(tempfile.TemporaryDirectory()), digest, payload)
            args = ['--cross']
        if build:
            if not (src / BUILDER).exists():
                raise NotRun(f'{sha[:12]} has no {BUILDER} to build its compiler with; pass --no-build')
            code = timed(BUILDER, ['python3', '-B', BUILDER, *args], cwd=src, env=env)
            if code != 0:
                say('the build failed; command not run')
                return code
        return timed(shlex.join(command), command, cwd=src)


def mac(host, sha, run_ref, build, first, digest, *command):
    home = Path.home()
    runs = mac_env(home)
    # The ref only carried the push: the commit's objects outlive it by git's two-week prune grace, and
    # dropping it before anything can be interrupted leaves none behind.
    subprocess.run(['git', '--git-dir=' + str(home / 'kova.git'), 'update-ref', '-d', run_ref],
                   stdin=subprocess.DEVNULL)
    payload = unframe() if host == 'macos' and digest else None
    watch_caller()
    holder = f'{host} at {sha[:12]}'
    with heavy(runs, holder, first == '1'):
        say(holder)
        if host == 'macos':
            return checkout_build_run(home / 'kova.git', runs / 'macos', sha, build == '1', list(command), digest, payload)
        if digest:
            payload, digest = cross_artifact(home / 'kova.git', sha, darwin=True)
        with lock(runs / 'linux.lock', 'the VM', holder):
            boot_vm(home, PAGE_SIZES[host])
            source = globals()['S']
            code, _ = spawn(vm_ssh(home, shlex.join(['python3', '-c', BOOT, source, '@vm', sha, build, digest, *command])),
                            stdin=subprocess.PIPE, feed=payload)
            stop_vm()
    if code == 255:
        raise NotRun('lost the connection to the VM (or the command exited 255)')
    return code


def mac_exec(host, name, *args):
    payload = unframe()
    home = Path.home()
    runs = mac_env(home)
    watch_caller()
    if host == 'macos':
        return run_file(runs, payload, name, *args)
    with lock(runs / 'linux.lock', 'the VM', f'{host}: {name}'):
        boot_vm(home, PAGE_SIZES[host])
        code, _ = spawn(vm_ssh(home, shlex.join(['python3', '-c', BOOT, globals()['S'], '@vm-exec', name, *args])),
                        stdin=subprocess.PIPE, feed=payload)
    if code == 255:
        raise NotRun('lost the connection to the VM (or the program exited 255)')
    return code


def vm_exec(name, *args):
    payload = unframe()
    runs = Path.home() / 'kova-runs'
    runs.mkdir(exist_ok=True)
    watch_caller()
    return run_file(runs, payload, name, *args)


def run_file(runs, payload, name, count, *args):
    """Run the cached program. The first count arguments list outputs; the rest are its argv."""
    count = int(count)
    folder = runs / 'exec'
    folder.mkdir(exist_ok=True)
    path = folder / (hashlib.sha256(payload).hexdigest()[:16] + '-' + name)
    if not path.exists():
        temp = path.with_suffix(f'.{os.getpid()}.part')
        copy_executable(payload, temp)
        temp.rename(path)
    if not count:
        return timed(name, [str(path), *args])
    with tempfile.TemporaryDirectory() as tmp, tempfile.TemporaryFile() as stdout:
        outputs = {arg: Path(tmp, Path(arg).name) for arg in args[:count]}
        command = [str(path)] + [outputs.get(arg, arg) for arg in args[count:]]
        code = timed(name, command, stdout=stdout)
        for output in outputs.values():
            written = not output.is_symlink() and output.is_file()
            sys.stdout.buffer.write(framed(output.read_bytes()) if written else b'-1\n')
        stdout.seek(0)
        shutil.copyfileobj(stdout, sys.stdout.buffer)
        return code


def mac_env(home):
    runs = home / 'kova-runs'
    runs.mkdir(exist_ok=True)
    # macOS's /usr/bin/python3, which runs this file there, is xcrun's: it adds SDKROOT, MANPATH, CPATH and
    # LIBRARY_PATH to the environment of what it starts, which a command typed in a terminal has none of. The
    # login shell's own environment, recorded before it started python3, replaces it.
    login = os.environ.get(LOGIN_ENV)
    if login is not None:
        os.environ.clear()
        os.environ.update(item.split('=', 1) for item in base64.b64decode(login).decode().split('\0') if '=' in item)
        for name in ('PWD', 'OLDPWD'):  # the shell's, not the checkout's
            os.environ.pop(name, None)
    zig = ''.join(f':{path}' for path in sorted((home / 'opt').glob('zig-*')))
    os.environ['PATH'] = f'{home}/opt/lima-{LIMA}/bin:{python3(runs)}{os.environ["PATH"]}{zig}'
    return runs


def python3(runs):
    """A directory to put first on PATH whose python3 is the newest Homebrew one (HOMEBREW_PREFIX's, else
    Apple silicon's or Intel's prefix), when macOS's own is older than 3.11, as the repository's tools need;
    else '', and a tool that needs a newer one fails."""
    if sys.version_info >= (3, 11):
        return ''
    prefixes = {os.environ.get('HOMEBREW_PREFIX') or '/opt/homebrew', '/opt/homebrew', '/usr/local'}
    found = sorted((p for prefix in prefixes for p in Path(prefix, 'bin').glob('python3.*') if p.name[8:].isdigit()),
                   key=lambda p: int(p.name[8:]))
    if not found or int(found[-1].name[8:]) < 11:
        return ''
    folder = runs / 'python'
    folder.mkdir(exist_ok=True)
    link = folder / 'python3'
    if not link.is_symlink() or os.readlink(link) != str(found[-1]):
        temp = folder / f'python3.{os.getpid()}.part'  # runs start at once: each its own
        temp.unlink(missing_ok=True)
        temp.symlink_to(found[-1])
        temp.rename(link)
    return f'{folder}:'


def heavy(runs, holder, first):
    """Wait for the Mac's one heavy run at a time, held as lock() holds its lock. A `first` caller waits holding
    first.lock, which every other caller waits for before it takes heavy.lock and checks after: one that finds it
    held lets heavy.lock go and waits again."""
    with open(runs / 'first.lock', 'a+') as ahead:
        if first:
            wait(ahead, fcntl.LOCK_EX, 'the Mac: another first run is ahead')
            return lock(runs / 'heavy.lock', 'the Mac', holder)
        while True:
            wait(ahead, fcntl.LOCK_SH, 'the Mac: a first run goes ahead')
            fcntl.flock(ahead, fcntl.LOCK_UN)
            queue = lock(runs / 'heavy.lock', 'the Mac', holder)
            try:
                fcntl.flock(ahead, fcntl.LOCK_SH | fcntl.LOCK_NB)
                return queue
            except BlockingIOError:
                queue.close()


def lock(path, what, holder):
    """Wait for the lock at path; it is held while the returned file is open, at most as long as this process."""
    queue = open(path, 'a+')

    def holder_now():
        queue.seek(0)
        return f'{what}: in use by {queue.read().strip() or "another run"}'
    wait(queue, fcntl.LOCK_EX, holder_now)
    queue.truncate(0)
    queue.write(f'{holder} since {time.strftime("%H:%M:%S")} (pid {os.getpid()})\n')
    queue.flush()
    return queue


def wait(file, mode, why):
    """flock file in mode; when that has to wait, first say what for (why, or what it returns)."""
    try:
        fcntl.flock(file, mode | fcntl.LOCK_NB)
    except BlockingIOError:
        say('waiting for ' + (why() if callable(why) else why))
        fcntl.flock(file, mode)


def vm_ssh(home, command):
    # Lima's config shares one connection between sessions, which failed now and then to pass a
    # session its descriptors; a connection per session costs a handshake.
    return ['ssh', '-F', str(home / '.lima' / VM / 'ssh.config'), '-o', 'BatchMode=yes', '-o', 'ControlMaster=no',
            '-o', 'ControlPath=none', 'lima-' + VM, command]


def boot_vm(home, page_size):
    """Start the VM on the kernel with page_size-byte pages, restarting it if it runs the other one."""
    with vm_busy:
        code, status = spawn(['limactl', 'list', '--format', '{{.Status}}', VM], quiet=True)
        if code != 0:
            raise NotRun(f'no VM {VM} on the Mac: run tools/remote_run.py setup')
        if status != 'Running':
            say('starting the VM')
            must(['limactl', 'start', '--tty=false', VM], 'starting the VM')
        if page_size_of(home) == page_size:
            return
        say(f'restarting the VM with {page_size}-byte pages')
        pick = "grep -e '+16k'" if page_size == 16384 else "grep -v -e '+16k'"
        must(vm_ssh(home, f'sudo grubby --set-default "$(ls -v /boot/vmlinuz-* | grep -v rescue | {pick} | tail -1)"'),
             'setting the default kernel')
        must(['limactl', 'stop', VM], 'stopping the VM')
        must(['limactl', 'start', '--tty=false', VM], 'starting the VM')
        if page_size_of(home) != page_size:
            raise NotRun(f'the VM did not boot with {page_size}-byte pages')


def stop_vm():
    """Stop the VM, which gives the Mac back its memory; the next run boots it (about 10 s). A failure leaves
    it running, which costs memory, not the run."""
    with vm_busy:
        code, output = spawn(['limactl', 'stop', VM], quiet=True)
    if code != 0:
        say(f'stopping the VM failed (exit {code}): {output[-500:]}')


def page_size_of(home):
    # The marker is the provisioning script's last step: a VM without it lacks tools.
    probe = 'test -e /var/lib/kova-build-host || { echo provisioning unfinished; exit 1; }; getconf PAGESIZE'
    return int(must(vm_ssh(home, probe), 'checking the VM'))


def vm(sha, build, digest, *command):
    payload = unframe() if digest else None
    home = Path.home()
    repo = home / 'kova.git'
    watch_caller()
    if not repo.exists():
        must(['git', 'init', '--bare', '--quiet', str(repo)], 'git init')
        (repo / 'objects' / 'info' / 'alternates').write_text('/mnt/kova.git/objects\n')
    (home / 'kova-runs').mkdir(exist_ok=True)
    return checkout_build_run(repo, home / 'kova-runs', sha, build == '1', list(command), digest, payload)


def setup(vm_config):
    home = Path.home()
    opt = home / 'opt'
    runs = mac_env(home)
    opt.mkdir(exist_ok=True)
    watch_caller()
    with heavy(runs, 'setup', False), lock(runs / 'linux.lock', 'the VM', 'setup'):  # it may start or restart the VM
        install(f'https://github.com/lima-vm/lima/releases/download/v{LIMA}/lima-{LIMA}-Darwin-arm64.tar.gz',
                LIMA_SHA256, opt / f'lima-{LIMA}', 0)
        repo = home / 'kova.git'
        if not repo.exists():
            must(['git', 'init', '--bare', '--quiet', str(repo)], 'git init')
        config = runs / (VM + '.yaml')
        if VM not in must(['limactl', 'list', '--quiet'], 'limactl list').split():
            config.write_text(vm_config)
            say(f'creating the VM {VM} (downloads Fedora and its packages)')
            with vm_busy:
                must(['limactl', 'create', '--tty=false', '--name=' + VM, str(config)], 'creating the VM')
                must(['limactl', 'start', '--tty=false', '--timeout=60m', VM], 'starting the VM')
                # Provisioning installed newer kernels; boot the one it chose.
                must(['limactl', 'stop', VM], 'stopping the VM')
        elif not config.exists() or config.read_text() != vm_config:
            say(f'the VM was made from another config: on the Mac, `limactl delete --force {VM}`, then setup again')
        boot_vm(home, 4096)
        packages = ' '.join(VM_PACKAGES)
        must(vm_ssh(home, f'rpm -q --quiet --whatprovides {packages} || sudo dnf -y install --setopt=install_weak_deps=False '
                          f'{packages}'), 'installing the C libraries cases link')
        say('macOS: ' + must(['limactl', '--version'], 'limactl'))
        say('VM: Linux ' + must(vm_ssh(home, 'uname -r'), 'VM'))
        stop_vm()
    return 0


def install(url, sha256, into, strip):
    """Unpack the archive at url, less its top strip directories, as the directory into: whole or not at all."""
    if into.exists():
        return
    say('installing ' + url)
    with tempfile.TemporaryDirectory() as temp:
        archive, unpacked = Path(temp) / url.rsplit('/', 1)[1], Path(temp) / 'unpacked'
        must(['curl', '-fsSL', '-o', str(archive), url], 'download')
        if hashlib.sha256(archive.read_bytes()).hexdigest() != sha256:
            raise NotRun(f'{url} does not match its pinned SHA-256')
        unpacked.mkdir()
        must(['tar', '-xf', str(archive), '-C', str(unpacked), f'--strip-components={strip}'], 'unpacking')
        shutil.move(str(unpacked), str(into))


def main():
    try:
        if 'S' not in globals():
            return caller(sys.argv[1:])
        # Runs crash on purpose: a core limit of exactly 1 byte (0 still pipes to a core handler); a hard 0 stays.
        resource.setrlimit(resource.RLIMIT_CORE, (1, 1) if resource.getrlimit(resource.RLIMIT_CORE)[1] else (0, 0))
        mode, args = sys.argv[1], sys.argv[2:]
        return {'@mac': mac, '@vm': vm, '@setup': setup, '@mac-exec': mac_exec, '@vm-exec': vm_exec}[mode](*args)
    except NotRun as e:
        say('not run: ' + str(e))
        return NOT_RUN


if __name__ == '__main__':
    sys.exit(main())
