"""Record which of the compiler's own functions run, so its release build can lay them side by side.

A small command runs about a fifth of the compiler's code. In the order it was compiled that fifth lies all over the
executable, and the kernel maps 64 KiB or more around each page touched, so most of the code counts as resident. Side
by side, a small build or test saves about 11 MiB of its peak memory.

release_seed.py records its first release compiler and builds the next two in that order. The list is made from the
source it orders and kept nowhere, so it can't go stale. Recording is a debugger's: a breakpoint at each function,
lifted when it is first hit. It needs Linux on x86-64 or arm64, and no privileges.

A process seeds its hashes at random, and some functions run only when two hashes collide. So the recorder gives each
command one fixed seed, written into its memory: otherwise two recordings of one compiler can differ, and so do the
compilers built from them. The compiler also starts more or fewer threads by how busy the machine is, and some
functions run only on a second thread. So each command gets one CPU. The release build records twice to prove that
nothing else is left to chance.
"""
import ctypes
import os
from pathlib import Path
import platform
import re
import signal
import subprocess
import time

SMALL = {
    'kova.toml': 'name = "small"\nversion = "0.1.0"\n',
    'src/main.kova': 'import std\nimport std::stdout\n\npub fn greeting(name: String) String {\n'
                     '    return "hello, ${name}"\n}\n\nfn main(io: std::Io) !std::IoError {\n'
                     '    try stdout::print("${greeting("world")}\\n", io)\n}\n',
    'src/main.test.kova': 'import std::testing\n\ntest "greeting" {\n'
                          '    testing::expect(greeting("Kova") == "hello, Kova")\n}\n',
}

# <sys/ptrace.h>; the breakpoint, the words of NT_PRSTATUS, the pc among them, and how far past a breakpoint it stops.
TRACEME, CONT, DETACH, SETOPTIONS, GETREGSET, SETREGSET = 0, 7, 17, 0x4200, 0x4204, 0x4205
FORK, CLONE = 1, 3
EXITKILL = 1 << 20
PRSTATUS = 1
WALL = 0x40000000 | 0x20000000  # __WALL, and __WNOTHREAD: another thread's children are that thread's to wait for
MACHINES = {'x86_64': (b'\xcc', 27, 16, 1), 'aarch64': (b'\x00\x00\x20\xd4', 34, 32, 0)}
libc = ctypes.CDLL(None, use_errno=True)


class Iovec(ctypes.Structure):
    _fields_ = [('base', ctypes.c_void_p), ('len', ctypes.c_size_t)]


def ptrace(request, pid, address=0, data=0):
    libc.ptrace.argtypes = [ctypes.c_long, ctypes.c_long, ctypes.c_void_p, ctypes.c_void_p]
    libc.ptrace.restype = ctypes.c_long
    if libc.ptrace(request, pid, address, data) < 0:
        raise OSError(ctypes.get_errno(), 'ptrace')


def functions(kova):
    """{address: symbol} of the functions Kova compiled, which the linker keeps together, and the (address, size) of
    the runtime's hash seed and of the keys it draws from it (lib/runtime/core/core.h)."""
    rows, hashes = {}, []
    for line in subprocess.check_output(['nm', '-S', '--defined-only', kova], text=True).splitlines():
        if not (row := re.fullmatch(r'(\w+) (?:(\w+) )?(\w) (.+)', line)):
            continue
        address, size, kind, name = row.groups()
        if kind in 'tT':
            rows[int(address, 16)] = name
        elif kind in 'bB' and name.startswith('kova_hash_'):
            hashes.append((int(address, 16), int(size, 16)))
    if sum(size for _, size in hashes) != 40:  # one word and four; a compiler may split them into several symbols
        raise ValueError(f'{kova}: no hash seed to fix; did the runtime rename it?')
    own = [address for address, name in rows.items() if '::' in name]
    first, last = min(own), max(own)
    return {address: name for address, name in sorted(rows.items()) if first <= address <= last}, hashes


def run(kova, args, rows, hashes, cwd, env):
    """The addresses in rows that this command enters."""
    pid = os.fork()
    if not pid:
        try:
            log = os.open(cwd / 'log', os.O_WRONLY | os.O_CREAT | os.O_TRUNC)
            os.dup2(log, 1)
            os.dup2(log, 2)
            os.chdir(cwd)
            os.setpgid(0, 0)  # isolate this command and any forks still stopped when tracing fails
            os.sched_setaffinity(0, {min(os.sched_getaffinity(0))})
            ptrace(TRACEME, 0)
            os.execve(kova, [str(kova), *args], env)
        finally:
            os._exit(127)
    _, state = os.waitpid(pid, 0)
    if not os.WIFSTOPPED(state):
        raise ValueError(f'cannot trace {kova}: {(cwd / "log").read_text()[-2000:]}')
    try:
        with open(f'/proc/{pid}/mem', 'r+b', buffering=0) as memory:
            hit, seeded, status = follow(pid, rows, hashes, memory.fileno())
    except BaseException as error:
        # A fork can still be stopped at detach. Kill the whole command, then reap all our tracees,
        # not just the leader. Neither a stuck task nor a cleanup error should hide the trace failure.
        try:
            os.killpg(pid, signal.SIGKILL)
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                if not os.waitpid(-pid, WALL | os.WNOHANG)[0]:
                    time.sleep(0.01)
            else:
                error.add_note(f'timed out reaping {pid}')
        except ChildProcessError:
            pass  # nothing left to reap
        except OSError as cleanup:
            error.add_note(f'reaping {pid}: {cleanup}')
        raise
    if not seeded:
        raise ValueError(f'kova {" ".join(args)}: its hash seed was never set')
    if status:
        raise ValueError(f'kova {" ".join(args)}: exit {status}\n{(cwd / "log").read_text()[-2000:]}')
    return hit


def follow(pid, rows, hashes, memory):
    """Run the stopped process pid to its end: the addresses in rows it enters, whether its hash seed was fixed, and
    its exit status."""
    trap, words, pc, past = MACHINES[platform.machine()]
    base = int(Path(f'/proc/{pid}/maps').read_text().split('-')[0], 16)
    # Only threads and forks. Both libc spawn and the C launcher in linux/spawn.h stay in C until exec;
    # tracing their vforked children would prevent the compiler from tracing its own tools. The recorded
    # commands never exec in place: only separate helper processes do that.
    ptrace(SETOPTIONS, pid, data=EXITKILL | 1 << FORK | 1 << CLONE)
    code = {address: os.pread(memory, len(trap), base + address) for address in rows}
    for address in rows:
        os.pwrite(memory, trap, base + address)
    ptrace(CONT, pid)
    hit, seeded = set(), False
    registers = (ctypes.c_uint64 * words)()
    vector = Iovec(ctypes.addressof(registers), ctypes.sizeof(registers))

    while True:
        task, state = os.waitpid(-pid, WALL)
        if not os.WIFSTOPPED(state):
            if task == pid:
                return hit, seeded, os.waitstatus_to_exitcode(state)
            continue
        stop, event = os.WSTOPSIG(state), state >> 16
        deliver = 0
        if event:
            pass
        elif stop == signal.SIGTRAP:
            ptrace(GETREGSET, task, PRSTATUS, ctypes.addressof(vector))
            address = registers[pc] - past - base
            if not seeded and any(any(os.pread(memory, size, base + at)) for at, size in hashes):
                # Start-up has just set the seed, and no function has hashed yet.
                for at, size in hashes:
                    os.pwrite(memory, b'\x01' * size, base + at)
                seeded = True
            if address in rows:
                hit.add(address)
                os.pwrite(memory, code[address], base + address)
                registers[pc] = base + address
                ptrace(SETREGSET, task, PRSTATUS, ctypes.addressof(vector))
        elif stop == signal.SIGSTOP:
            # The child's stop can precede the parent's fork event. Only threads share our breakpoints.
            if not Path(f'/proc/{pid}/task/{task}').exists():
                # A fork copied the breakpoints at some earlier instant, before other threads could lift more.
                with open(f'/proc/{task}/mem', 'r+b', buffering=0) as copy:
                    for address, original in code.items():
                        os.pwrite(copy.fileno(), original, base + address)
                ptrace(DETACH, task)
                continue
        else:
            deliver = stop
        ptrace(CONT, task, data=deliver)


def record(kova, source, work, env):
    """The symbols of the functions of KOVA that run, a line each: those of a small command first, then what each
    further command adds, the last two over SOURCE, the compiler's own. WORK is an empty directory."""
    for name, text in SMALL.items():
        (work / 'small' / name).parent.mkdir(parents=True, exist_ok=True)
        (work / 'small' / name).write_text(text)
    rows, hashes = functions(kova)
    order = {}
    for args in (['check', 'small'], ['build', '--out-dir=out', 'small'], ['test', 'small'],
                 ['build', '--release', '--out-dir=out', 'small'],
                 ['check', str(source)], ['build', '--out-dir=out', str(source / 'cmd/kova')]):
        order.update(dict.fromkeys(sorted(run(kova, args, rows, hashes, work, env))))
    return ''.join(f'{rows[address]}\n' for address in order)
