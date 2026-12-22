#!/usr/bin/env python3
"""Force each kind of crash in the compiler itself, then in a program and in tests it runs."""
import os
from pathlib import Path
import re
import resource
import shutil
import signal
import struct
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


def stack(size):
    """Below 8 MiB, as macOS's default is, the compiler runs its command on a second thread, which would
    go on and print while the main one crashes. Only the panic needs that thread."""
    resource.setrlimit(resource.RLIMIT_STACK, (size, resource.getrlimit(resource.RLIMIT_STACK)[1]))


def hooks(exe):
    """The size of the ELF section `kova_stack`: the table of what the compiler's runtime offers it."""
    data = Path(exe).read_bytes()
    table, (each, count, names) = struct.unpack_from('<Q', data, 40)[0], struct.unpack_from('<HHH', data, 58)
    # Of each section: its name, type, flags, address, offset and size.
    sections = [struct.unpack_from('<IIQQQQ', data, table + each * i) for i in range(count)]
    text = sections[names][4]
    [size] = [s[5] for s in sections if data.startswith(b'kova_stack\0', text + s[0])]
    return size


def start(kind, exe=kova):
    return subprocess.Popen([exe, 'check', scratch / 'package'], cwd=scratch, env=forced(kind), text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            preexec_fn=lambda: stack((4 if kind == 'panic' else 16) << 20))


def ended(kind, child, status, said):
    out, err = child.communicate(timeout=60)
    shown = f'{kind}: status {child.returncode}, wanted {-status}\n{out}{err}'
    assert child.returncode == -status, shown
    assert re.fullmatch(said, err), shown


# The library alone changes nothing: the compiler still knows its own executable and finds its files.
env = forced('')
del env['KOVA_CRASH']
child = subprocess.run([kova, 'check', scratch / 'package'], cwd=scratch, env=env, text=True, capture_output=True, timeout=60)
assert child.returncode == 0, child.stderr

# Nor does a link it was run by that names another program before its own start-up code runs.
link = scratch / 'relinked'
link.symlink_to(Path(kova).resolve())
child = subprocess.run([link, 'check', scratch / 'package'], cwd=scratch, env=dict(env, KOVA_RELINK=str(link)), text=True,
                       capture_output=True, timeout=60)
assert child.returncode == 0 and link.samefile('/bin/sh'), child.stderr
link.unlink()

# Each ends by the signal it would have without the line, which its parent sees.
address = r'at address 0x[0-9a-f]+\n'
trap = signal.SIGTRAP if os.uname().machine in ('arm64', 'aarch64') else signal.SIGILL
trapped = ('Trap ' if trap == signal.SIGTRAP else 'Illegal instruction ') + address
# What a bus error adds, as a mapped file of the install that is cut short raises one.
changed = (r'This is no bug if the files of this Kova install changed while it ran: '
           r'put each version in a new directory\.\n')
overflow = r'(?:Segmentation fault ' + address + '|Bus error ' + address + changed + ')'
overflow += r'panic: stack overflow [^\n]*\n(?:  [^\n]*\n)*'
for kind, status, said in [
        ('access', signal.SIGSEGV, 'Segmentation fault at address 0x10\n'),
        ('bus', signal.SIGBUS, 'Bus error ' + address + changed),
        ('trap', trap, trapped),
        ('divide', signal.SIGFPE, 'Arithmetic exception\n'),
        ('abort', signal.SIGABRT, 'Aborted\n'),
        # On the alternate stack; the runtime's panic follows.
        ('overflow', signal.SIGABRT, overflow)]:
    ended(kind, start(kind), status, LINE + said)
# A panic is told through the runtime the compiler is linked with. `kova-threads` always has this
# checkout's. On Linux `kova` may come straight from an older compiler, with its older runtime, whose
# table is shorter: the line then comes only as the panic aborts. Any other says it first.
panic = r"panic: the system can't start another thread[^\n]*\n(?:  [^\n]*\n)*"
threads = Path(kova).with_name('kova-threads')
ended('panic, threads', start('panic', threads), signal.SIGABRT, LINE + panic)
older = not mac and hooks(kova) < hooks(threads)
ended('panic', start('panic'), signal.SIGABRT, panic + LINE + r'Aborted\n' if older else LINE + panic)
# Threads that crash at once say it once, whole.
for _ in range(20):
    ended('race', start('race'), signal.SIGSEGV, LINE + r'Segmentation fault at address 0x10\n')

# An abort another process sends is no bug of the compiler's; a fault's signal ends it too.
for sent, said in [
        (signal.SIGABRT, ''),
        (signal.SIGSEGV, LINE + r'Segmentation fault\n'),
        (signal.SIGBUS, LINE + r'Bus error\n'),
        (signal.SIGFPE, LINE + r'Arithmetic exception\n'),
        (signal.SIGTRAP, LINE + r'Trap\n')]:
    child = start('wait')
    assert child.stdout.read(5) == 'ready'
    child.send_signal(sent)
    ended(f'sent {sent.name}', child, sent, said)
# Sent to a compiler at work, it ends it the first time too. macOS gives it the address of the last
# page the thread was given, as a fault's.
for sent, what in [(signal.SIGSEGV, 'Segmentation fault'), (signal.SIGBUS, 'Bus error')] * 5:
    child = start('busy')
    assert child.stdout.read(5) == 'ready'
    child.send_signal(sent)
    ended(f'sent {sent.name} at work', child, sent, LINE + what + (rf'(?: at address 0x[0-9a-f]+)?\n(?:{changed})?' if mac else r'\n'))


def ran(*args):
    child = subprocess.run([kova, *args], cwd=scratch, text=True, capture_output=True, timeout=300)
    text = child.stdout + child.stderr
    assert 'which is a bug' not in text and not re.search('^panic', text, re.M), (args, text)
    return child.returncode, text


# A program's crash, and a test's, is its own: it finds no handler of the compiler's.
for release in ([], ['--release']):
    status, text = ran('run', *release, 'package')
    assert status == 128 + signal.SIGSEGV, (status, text)
    for package, test, number in [('package', 'a bad access', signal.SIGSEGV), ('loaded', 'a signal sent', signal.SIGILL)]:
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
