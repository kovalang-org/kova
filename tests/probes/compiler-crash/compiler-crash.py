#!/usr/bin/env python3
"""Force each kind of crash in the compiler itself, then in a program and in tests it runs."""
import os
from pathlib import Path
import re
import resource
import shutil
import signal
import subprocess
import sys

kova, scratch = sys.argv[1], Path(sys.argv[2])
here = Path(__file__).resolve().parent
mac = sys.platform == 'darwin'
LINE = (r'kova \S+ crashed, which is a bug: please report it at https://github\.com/kovalang-org/kova/issues '
        r'with the source, the command and what `kova version` prints\n')

for name in ('package', 'loaded'):
    shutil.copytree(here / name, scratch / name, dirs_exist_ok=True)
force = scratch / ('force.dylib' if mac else 'force.so')
subprocess.run(['cc', '-O0', '-shared', '-fPIC', here / 'force.c', '-o', force, '-pthread'], check=True)


def forced(kind):
    return dict(os.environ, KOVA_CRASH=kind, **{'DYLD_INSERT_LIBRARIES' if mac else 'LD_PRELOAD': str(force)})


def small_stack():
    resource.setrlimit(resource.RLIMIT_STACK, (4 << 20, resource.getrlimit(resource.RLIMIT_STACK)[1]))


def start(kind):
    return subprocess.Popen([kova, 'check', scratch / 'package'], cwd=scratch, env=forced(kind), text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            preexec_fn=small_stack if kind == 'panic' else None)


def ended(kind, child, status, said):
    out, err = child.communicate(timeout=60)
    shown = f'{kind}: status {child.returncode}, wanted {-status}\n{out}{err}'
    assert child.returncode == -status, shown
    assert re.fullmatch(said, err), shown


# Each ends by the signal it would have without the line, which its parent sees.
address = r'at address 0x[0-9a-f]+\n'
trap = signal.SIGTRAP if os.uname().machine in ('arm64', 'aarch64') else signal.SIGILL
# macOS gives a trap no address; Linux does on both processors.
trapped = r'Trap\n' if mac else ('Trap ' if trap == signal.SIGTRAP else 'Illegal instruction ') + address
overflow = r'(?:Segmentation fault|Bus error) ' + address + r'panic: stack overflow [^\n]*\n(?:  [^\n]*\n)*'
for kind, status, said in [
        ('access', signal.SIGSEGV, 'Segmentation fault at address 0x10\n'),
        ('bus', signal.SIGBUS, 'Bus error ' + address),
        ('trap', trap, trapped),
        ('divide', signal.SIGFPE, 'Arithmetic exception\n'),
        ('abort', signal.SIGABRT, 'Aborted\n'),
        # On the alternate stack; the runtime's panic follows.
        ('overflow', signal.SIGABRT, overflow),
        ('panic', signal.SIGABRT, r"panic: the system can't start another thread[^\n]*\n(?:  [^\n]*\n)*")]:
    ended(kind, start(kind), status, LINE + said)
# Threads that crash at once say it once, whole.
for _ in range(20):
    ended('race', start('race'), signal.SIGSEGV, LINE + r'Segmentation fault at address 0x10\n')

# An abort another process sends is no bug of the compiler's; a fault's signal ends it too.
for sent, said in [(signal.SIGABRT, ''), (signal.SIGSEGV, LINE + r'Segmentation fault\n')]:
    child = start('wait')
    assert child.stdout.read(5) == 'ready'
    child.send_signal(sent)
    ended(f'sent {sent.name}', child, sent, said)


def ran(*args):
    child = subprocess.run([kova, *args], cwd=scratch, text=True, capture_output=True, timeout=300)
    text = child.stdout + child.stderr
    assert 'which is a bug' not in text and not re.search('^panic', text, re.M), (args, text)
    return child.returncode, text


# A program's crash, and a test's, is its own: it finds no handler of the compiler's.
for release in ([], ['--release']):
    status, text = ran('run', *release, 'package')
    assert status == 128 + signal.SIGSEGV, (status, text)
    for package, test, number in [('package', 'a bad access', signal.SIGSEGV), ('loaded', 'a fault raised', signal.SIGILL)]:
        status, text = ran('test', *release, package)
        assert status == 1 and f'"{test}"\n      killed by signal {number}\n' in text, (status, text)
        assert '1 test: 0 passed, 1 failed' in text, text
        # Where it crashed, which only macOS says.
        note = re.search(rf'\n      \S+ \(pid \d+\) crashed by signal {number}: [^\n]*\n        at 0x[^\n]*\n(?:        [^\n]*\n)*', text)
        assert bool(note) == mac, text
        if mac:
            named = 'bad_access+0x' if package == 'package' else 'test image+0x'
            assert named in note[0], text
print('compiler-crash: ok')
