#!/usr/bin/env python3
"""A real PTY, with fatal exits triggered only after the terminal mode changes."""
from contextlib import contextmanager
import fcntl
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import termios
import time

from program_exit import probe_child, wait_for_program_exit

kova = Path(sys.argv[1]).resolve()
here = Path(__file__).resolve().parent
fatal = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP, signal.SIGQUIT)
watchdog = 20


def stop(_sig, _frame):
    # Unwind the context that owns the child in its separate PTY session.
    sys.exit(124)


signal.signal(signal.SIGTERM, stop)


def build(argv, **kwargs):
    # Stay in the runner's process group so its watchdog covers compilation.
    subprocess.run(argv, check=True, **kwargs)


@contextmanager
def terminal(argv, env, *, ignored=None, redirected=False):
    master, slave = pty.openpty()
    name = os.ttyname(slave)

    def attach():
        os.setsid()
        fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
        for sig in fatal:
            signal.signal(sig, signal.SIG_IGN if sig == ignored else signal.SIG_DFL)

    try:
        first = termios.tcgetattr(slave)
        stream = subprocess.PIPE if redirected else slave
        with probe_child(argv, env=env, stdin=stream, stdout=stream, stderr=stream,
                         preexec_fn=attach, kill_group=True) as child:
            yield master, slave, child
            # Ignore the encoding of the baud rate; termios may record it
            # explicitly after the first tcsetattr, as in the tty case.
            last = final_mode(slave, name)
            assert first[:2] == last[:2] and first[3] == last[3] and first[6] == last[6], (
                'terminal mode was not restored', argv, first, last)
    finally:
        os.close(master)
        os.close(slave)


def final_mode(slave, name):
    if sys.platform == 'linux':
        return termios.tcgetattr(slave)
    # macOS revokes a session's controlling terminal, every descriptor of it, once its leader
    # exits: read the mode the program left through a new one.
    fd = os.open(name, os.O_RDWR | os.O_NOCTTY)
    try:
        return termios.tcgetattr(fd)
    finally:
        os.close(fd)


def ready(master, slave, child, text, *, raw=None, unexpected=None):
    deadline = time.monotonic() + watchdog
    shown = b''
    while (remaining := deadline - time.monotonic()) > 0:
        if select.select([master], [], [], min(remaining, .01))[0]:
            shown += os.read(master, 4096)
        if text in shown:
            if raw is None:
                return
            mode = termios.tcgetattr(slave)[3]
            if not mode & termios.ECHO and bool(mode & termios.ICANON) != raw:
                return
        if unexpected is not None and unexpected in shown:
            break
        if child.poll() is not None and not select.select([master], [], [], 0)[0]:
            break
    raise AssertionError((child.args, child.poll(), text, shown))


def expect_exit(child, status, *, capture_stderr=False):
    if status in (-signal.SIGABRT, -signal.SIGQUIT):
        wait_for_program_exit(child, time.monotonic() + watchdog)
    # Bound collection, including pipe EOF, independently of the probe cap.
    deadline = time.monotonic() + watchdog
    got = child.wait(timeout=watchdog)
    assert got == status, (child.args, got, status)
    if capture_stderr:
        return child.communicate(timeout=max(0, deadline - time.monotonic()))[1]


with tempfile.TemporaryDirectory(prefix='tty-fatal-', dir=os.getenv('TMPDIR', '/var/tmp')) as tmp:
    root = Path(tmp)
    pkg = root / 'program'
    pkg.mkdir()
    shutil.copyfile(here / 'tty_fatal.kova', pkg / 'main.kova')
    env = dict(os.environ, TMPDIR=tmp, XDG_CACHE_HOME=str(root / 'cache'))
    # On Linux alone: sanitized code, the race interposer (LD_PRELOAD into the sanitized route's shared runtime)
    # and the C host (the runtime built with Linux's I/O backend); and a program of Kova alone builds with no C
    # compiler, where macOS links every program through its `cc`.
    linux = sys.platform == 'linux'
    race = root / 'libtty-race.so'
    if linux:
        build(['cc', '-D_GNU_SOURCE', '-Wall', '-Wextra', '-Werror', '-shared', '-fPIC', '-pthread',
               here / 'tty-fatal-race.c', '-o', race, '-ldl'])
    output = root / 'bin'
    output.mkdir()
    program = output / 'main'
    key_prompt = b'press a key: '
    for tier in ('dev', 'release'):
        flags = [] if tier == 'dev' else ['--release']
        # The checking heap has its own OOM policy rather than ASan's.
        build_env = dict(env, CC='/dev/null') if linux else env
        build([kova, 'build', '--out-dir=.', *flags, '--internal-checked-heap', pkg / 'main.kova'], cwd=output, env=build_env)
        for mode, sig, message in (('pipe', signal.SIGPIPE, None),
                                   ('panic', signal.SIGABRT, b'panic during raw read'),
                                   ('oom', signal.SIGABRT, b'out of memory')):
            with terminal([program, mode], env, redirected=True) as (master, slave, child):
                ready(master, slave, child, key_prompt, raw=True)
                if mode == 'pipe':
                    child.stdout.close()
                child.stdin.write(b'x')
                child.stdin.flush()
                diagnostic = expect_exit(child, -sig, capture_stderr=True)
                if message is None:
                    assert not diagnostic, diagnostic
                else:
                    assert b'panic: ' + message + b' at ' in diagnostic, diagnostic
        print(f'tty exit (checking heap {tier}): closed stdout, panic and OOM with two raw holds', flush=True)
        for route in ('static', 'sanitized-runtime') if linux else ('static',):
            route_flags = ['--sanitize'] if route == 'sanitized-runtime' else []
            # Build once per route and tier before opening a PTY.
            build([kova, 'build', '--out-dir=.', *flags, *route_flags, pkg / 'main.kova'], cwd=output, env=build_env)
            for mode, text in (('raw', key_prompt), ('secret', b'password: '), ('secret-in-raw', b'password: ')):
                for sig in fatal:
                    with terminal([program, mode], env) as (master, slave, child):
                        ready(master, slave, child, text, raw=(mode == 'raw'))
                        child.send_signal(sig)
                        expect_exit(child, -sig)
            for mode in ('stop-before', 'stop-inside'):
                with terminal([program, mode], env) as (master, slave, child):
                    ready(master, slave, child, b'waiting for a signal', raw=True)
                    child.send_signal(signal.SIGINT)
                    ready(master, slave, child, b'stop requested; ' + key_prompt, raw=True)
                    child.send_signal(signal.SIGINT)
                    expect_exit(child, -signal.SIGINT)
            with terminal([program, 'raw'], env, ignored=signal.SIGHUP) as (master, slave, child):
                ready(master, slave, child, key_prompt, raw=True)
                child.send_signal(signal.SIGHUP)
                os.write(master, b'x')
                expect_exit(child, 0)
            print(f'tty fatal ({route} {tier}): raw, secret and nested secret × 4 signals; Stop.on in both orders; ignored HUP', flush=True)
            if route == 'static':
                continue  # Only the dynamically linked runtime can load the race interposer.
            for point in ('arm', 'before-set', 'after-set', 'disarm'):
                race_env = dict(env, LD_PRELOAD=str(race), KOVA_TTY_PROBE_SIGNAL_AT=point)
                with terminal([program, 'raw'], race_env) as (master, slave, child):
                    try:
                        if point == 'disarm':
                            ready(master, slave, child, key_prompt, raw=True)
                            os.write(master, b'x')
                        else:
                            ready(master, slave, child, b'injecting SIGTERM', unexpected=key_prompt)
                        expect_exit(child, -signal.SIGTERM)
                    except (AssertionError, subprocess.TimeoutExpired) as error:
                        raise AssertionError((route, tier, point)) from error
            print(f'tty fatal ({route} {tier}): 4 transition races', flush=True)

        if not linux:
            continue
        # No I/O worker ever runs in this host's copy of the runtime, so GCC 13 knows that the
        # current one is NULL and warns of the code that would use it.
        cc = ['cc', '-D_GNU_SOURCE', '-Wall', '-Wextra', '-Werror', '-Wno-psabi', '-Wno-array-bounds', '-pthread',
              '-O0' if tier == 'dev' else '-O2']
        src = here / 'tty-fatal-host.c'
        runtime = here.parents[2] / "lib"
        host = root / 'host'
        for flags in (['-DKOVA_LIBRARY'], []):
            lib = root / 'libtty-probe.so'
            build([*cc, *flags, '-shared', '-fPIC', '-I', runtime, src, '-o', lib, '-lm'])
            build([*cc, '-DPROBE_HOST', src, lib, '-o', host])
            with terminal([host, *([] if flags else ['program'])], env) as (_, _, child):
                expect_exit(child, 0)
        print(f'tty fatal ({tier}): overlapping raw on two threads; C library installs nothing; C program preserves host and ignored actions and disarms', flush=True)
