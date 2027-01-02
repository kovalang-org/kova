"""Program fixtures: byte streams, terminal input, signals and C library hosts."""

from contextlib import ExitStack
import errno
import fcntl
import json
import os
from pathlib import Path
import re
import select
import signal
import struct
import subprocess
import sys
import termios



def lines(path):
    if path.exists():
        for line in path.read_bytes().decode().split('\n'):
            if line and not line.startswith('#'):
                yield line


def words(line):
    if line.count("'") % 2:
        raise ValueError(f'unclosed quote: {line}')
    return re.findall(r"(?:[^ ']|'[^']*')+", line)


def plain(word):
    return word.replace("'", '')


def variable(word):
    return re.match(r"[^'=][^']*?=", word) and not plain(word).startswith('--')


def status(code):
    return (f'exit: {signal.Signals(-code).name if code < 0 else code}\n').encode()


def quoted(text, env):
    text = text.replace(os.fsencode(env['TMPDIR']), b'$TMPDIR')
    return (b'| ' + text.removesuffix(b'\n').replace(b'\n', b'\n| ') + b'\n'
            + (b'' if text.endswith(b'\n') else b'(no newline at the end)\n'))


def asan_snapshot(env):
    # sanitizer() discards the stack. Don't launch an external symbolizer for it:
    # the helper can still be exiting when the watchdog checks for descendants.
    options = env.get('ASAN_OPTIONS', '')
    env['ASAN_OPTIONS'] = options + ':symbolize=0' if options else 'symbolize=0'


def sanitizer(text):
    match = re.search(rb'^(?:=*\n)?[^\n]*?ERROR: AddressSanitizer: ([^\n]*)', text, re.M)
    if not match:
        return text
    return (text[:match.start()] + b'AddressSanitizer: ' + match[1].partition(b' on ')[0]
            + b' (the rest of its report differs on each run)\n')


def streams(result, env):
    code, out, err = result
    return ((b'stdout:\n' + quoted(out, env) if out else b'')
            + (b'stderr:\n' + quoted(err, env) if err else b'') + status(code))


def tty_steps(path):
    escapes = {r'\n': b'\n', r'\r': b'\r', r'\t': b'\t', r'\\': b'\\'}

    def key(match):
        token = match[0].decode()
        if token in escapes:
            return escapes[token]
        if len(token) == 4:
            return bytes.fromhex(token[2:])
        raise ValueError(f'invalid terminal escape: {token}')

    if not path.is_file():
        raise ValueError(f'missing terminal input: {path}')
    for line in lines(path):
        mode, prompt, keys = map(plain, words(line))
        if mode not in ('line', 'secret', 'raw'):
            raise ValueError(f'invalid terminal mode: {mode}')
        yield line, mode, prompt.encode(), re.sub(rb'\\(?:x[\da-fA-F]{2}|.?)', key, keys.encode())


class DarwinChild:
    """Observe direct exit independently of writers inherited by descendants."""

    def __init__(self, stack, child):
        self.queue = select.kqueue()
        stack.callback(self.queue.close)
        event = select.kevent(child.pid, filter=select.KQ_FILTER_PROC, fflags=select.KQ_NOTE_EXIT,
                              flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT)
        try:
            self.queue.control([event], 0, 0)
        except ProcessLookupError:
            # An exiting child can disappear from EVFILT_PROC before its
            # status is waitable. No exit event will arrive; reap it here.
            child.wait()
            self.exited = True
        else:
            self.exited = child.poll() is not None
        self.pending = None

    def ready(self, streams, timeout=None):
        if not self.exited:
            reads = [select.kevent(fd, filter=select.KQ_FILTER_READ, flags=select.KQ_EV_ADD | select.KQ_EV_ONESHOT)
                     for fd in streams]
            events = self.queue.control(reads, len(reads) + 1, timeout)
            self.exited = any(e.filter == select.KQ_FILTER_PROC for e in events)
            if not self.exited:
                return [streams[e.ident] for e in events]
        # An orphan can even keep *writing*. Drain only the bytes buffered
        # at direct exit, then let the supervisor diagnose the survivor.
        if self.pending is None:
            self.pending = {fd: struct.unpack('i', fcntl.ioctl(fd, termios.FIONREAD, bytes(4)))[0] for fd in streams}
        return [stream for fd, stream in streams.items() if self.pending[fd]]

    def read(self, fd, size):
        if not self.exited:
            return os.read(fd, size)
        block = os.read(fd, min(size, self.pending[fd]))
        self.pending[fd] -= len(block)
        return block


def terminal(argv, cwd, env, steps):
    def controlling_terminal():
        os.setsid()
        fcntl.ioctl(0, termios.TIOCSCTTY, 0)

    master, slave = os.openpty()
    with os.fdopen(master, 'rb', buffering=0), os.fdopen(slave, 'rb', buffering=0) as side, ExitStack() as stack:
        termios.tcsetwinsize(slave, (30, 100))
        before = termios.tcgetattr(master)
        child = subprocess.Popen(argv, cwd=cwd, env=env, stdin=slave, stdout=slave, stderr=slave,
                                 preexec_fn=controlling_terminal)
        side.close()
        watch = DarwinChild(stack, child) if sys.platform == 'darwin' else None
        shown = bytearray()
        typed = start = 0
        while True:
            # A prompt can precede the terminal mode change that makes it safe to type.
            ready = watch.ready({master: master}, .01) if watch else select.select([master], [], [], .01)[0]
            if watch and watch.exited and not ready:
                break
            if ready:
                try:
                    block = watch.read(master, 4096) if watch else os.read(master, 4096)
                except OSError as exc:
                    if exc.errno != errno.EIO:
                        raise
                    break
                if not block:
                    break
                shown.extend(block)
            if typed < len(steps):
                _, mode, prompt, keys = steps[typed]
                at = shown.find(prompt, start)
                flags = termios.tcgetattr(master)[3]
                now = 'raw' if not flags & termios.ICANON else 'line' if flags & termios.ECHO else 'secret'
                if at >= 0 and mode == now:
                    while keys:
                        keys = keys[os.write(master, keys):]
                    typed += 1
                    start = at + len(prompt)
        code = child.wait()
        after = termios.tcgetattr(master)
        restored = all(before[i] == after[i] for i in (0, 1, 3, 6))  # input, output, local, control characters
    tail = b''.join(f'not typed: {step[0]}\n'.encode() for step in steps[typed:])
    return (code, bytes(shown), b''), tail + (b'mode: as found\n' if restored else b'mode: changed\n')


def command(argv, cwd, env, *, stdin=subprocess.DEVNULL, stdout=None, head=None, signals=()):
    # Both streams must behave like pipes, including backpressure and broken pipes.
    # Watch the direct child too: an orphan holding a pipe must not stall the worker.
    child = subprocess.Popen(argv, cwd=cwd, env=env, stdin=stdin, stderr=subprocess.PIPE,
                             stdout=subprocess.PIPE if stdout is None else stdout,
                             process_group=0 if signals else None)
    out, err = bytearray(), bytearray()
    sent = lines_seen = head_end = 0
    with ExitStack() as stack:
        watch = DarwinChild(stack, child) if sys.platform == 'darwin' else None
        pidfd = None
        if not watch:
            pidfd = os.pidfd_open(child.pid)
            stack.callback(os.close, pidfd)
        pipes = {stack.enter_context(stream) for stream in (child.stdout, child.stderr) if stream}
        if head == 0:
            pipes.remove(child.stdout)
            child.stdout.close()
        exited = False
        while pipes:
            if watch:
                ready = watch.ready({stream.fileno(): stream for stream in pipes})
            else:
                ready, _, _ = select.select(list(pipes) if exited else [pidfd, *pipes], [], [], 0 if exited else None)
            if not ready:
                break  # drained all pending bytes after exit
            for stream in ready:
                if stream == pidfd:
                    exited = True
                    continue
                block = watch.read(stream.fileno(), 65536) if watch else os.read(stream.fileno(), 65536)
                if not block:
                    pipes.remove(stream)
                elif stream is child.stderr:
                    err.extend(block)
                elif head is not None:
                    # The reference head reader accepts complete lines in a 4 KiB buffer.
                    out.extend(block)
                    while lines_seen < head:
                        at = out.find(b'\n', head_end, head_end + 4096)
                        if at < 0:
                            break
                        head_end = at + 1
                        lines_seen += 1
                    if lines_seen == head or len(out) - head_end >= 4096:
                        pipes.remove(stream)
                        stream.close()
                else:
                    out.extend(block)
                    lines_seen += block.count(b'\n')
                    while sent < min(lines_seen, len(signals)) and child.returncode is None:
                        sig = signals[sent]
                        sent += 1
                        try:
                            os.kill(-child.pid if sig == signal.SIGINT else child.pid, sig)
                        except ProcessLookupError:
                            break
    if head is not None:
        del out[head_end:]
    code = child.wait()
    return code, bytes(out), bytes(err)


def run_args(line):
    args = words(line)
    flags = []
    while args and plain(args[0]).startswith('--'):
        flags.append(plain(args.pop(0)))
    for arg in args:
        if plain(arg).startswith('--'):
            raise ValueError(f'flag after variable: {line}')
        if not variable(arg):
            break
    return flags, args


class MissingInput(FileNotFoundError):
    pass


def program(case, cwd, line, flags, args, *, build=None):
    env = case.env.copy()
    while args and variable(args[0]):
        key, value = plain(args.pop(0)).split('=', 1)
        env[key] = value.replace('$TMPDIR', case.env['TMPDIR'])
    args = [plain(arg).replace('$TMPDIR', case.env['TMPDIR']) for arg in args]
    steps = None
    signals = []
    redirects = {}
    windows = build and case.windows
    remote_files = build and (case.windows or case.android)
    relay = {}
    with ExitStack() as files:
        if args[-3:-1] == ['&', 'tty']:
            steps = list(tty_steps(cwd / args[-1]))
            del args[-3:]
        elif args[-3:-1] == ['&', 'kill']:
            while args[-3:-1] == ['&', 'kill']:
                signals.insert(0, {'-INT': signal.SIGINT, '-TERM': signal.SIGTERM, '-HUP': signal.SIGHUP}[args[-1]])
                del args[-3:]
            if windows:
                relay['events'] = [sig.name for sig in signals]
            else:
                redirects['signals'] = signals
        elif args[-4:-1] == ['|', 'head', '-n'] and args[-1].isdecimal():
            (relay if remote_files else redirects)['head'] = int(args[-1])
            del args[-4:]
        elif args[-2:-1] == ['>']:
            redirects['stdout'] = files.enter_context(open(args[-1], 'wb', opener=lambda p, f: os.open(p, f & ~os.O_TRUNC)))
            del args[-2:]
        if steps is None and args[-2:-1] == ['<']:
            try:
                source = cwd / args[-1]
                if remote_files and source.parent == Path(env['TMPDIR']):
                    # The producer and reader run there. Neither Linux pass has the file.
                    relay['input_file'] = source.name
                else:
                    redirects['stdin'] = files.enter_context(source.open('rb'))
            except FileNotFoundError as exc:
                raise MissingInput(exc.errno, exc.strerror, exc.filename) from exc
            del args[-2:]
        if set(args) & {'<', '>', '|', '&'}:
            raise ValueError(f'invalid redirect: {line}')
        runtime = [] if build else case.runtime(flags)
        if build:
            argv = [*build(flags, env), *args[1:]]
            if relay:
                env['KOVA_INTERNAL_REDIRECTS'] = json.dumps(relay)
        else:
            argv = case.compiler_argv([case.kova, 'run', *case.release(flags), *runtime,
                                       '--internal-report-run-fault', *flags, case.target])
            if len(args) > 1:
                argv += ['--', *args[1:]]
        if steps is not None:
            (code, shown, _), tail = terminal(argv, cwd, env, steps)
            shown = shown.replace(b'\r\n', b'\n')
        else:
            if '--sanitize' in flags or '--sanitize' in runtime:
                asan_snapshot(env)
            code, out, shown = command(argv, cwd, env, **redirects)
    if build and case.mobile:
        case.device_exits(1, code, output=shown)
    hard = (signal.SIGSEGV, signal.SIGILL, signal.SIGBUS, signal.SIGFPE, signal.SIGTRAP)
    if -code in hard or (not build and code - 128 in hard and shown.endswith(b'\nnative program crashed\n')):
        raise ValueError('native program crashed')
    if build:
        if case.emulated and not case.windows and (code < 0 or code > 128):
            number = -code if code < 0 else code - 128
            shown = re.sub(rb'qemu: uncaught target signal %d \([^\n]*\n\Z' % number, b'', shown)
        if code < 0:
            # A supervisor re-raises the first scripted signal on abnormal exit.
            # A signal from the program itself instead becomes a shell status.
            if windows:
                # The relay raises the scripted signal only for a console exit, never for a crash.
                if -code not in signals:
                    code = 128 - code
            else:
                code = -signals[0] if signals and b'\n' in out else 128 - code
        if case.verify_lowered:
            case.actions[-1]['exit'] = code
    else:
        if code < 0 and -code not in signals:
            raise ValueError(f'run interrupted ({code})')
        case.reject_blocked('run', code, shown)
    shown = case.io_notes(shown)
    if steps is not None:
        return (b'terminal:\n' + quoted(shown, case.env) if shown else b'') + tail + status(code)
    return streams((code, out, sanitizer(shown)), case.env)


def symbols(path, option):
    code, out, err = command(['nm', option, '--defined-only', path], None, None)
    if code:
        raise ValueError(f'nm failed: {err!r}')
    names = [line.split()[-1] for line in out.splitlines() if len(line.split()) >= 2]
    if sys.platform == 'darwin':
        names = [name.removeprefix(b'_') for name in names]
    return sorted(name for name in names if not re.match(rb'__(?:start_|stop_|.*san_)', name))


def header_functions(text):
    declarations = [line.partition(b'/*')[0].rstrip() for line in text.splitlines()]
    return sorted(re.split(rb'[ *]', line.partition(b'(')[0].rstrip())[-1] for line in declarations
                  if line.endswith(b');') and not line.startswith((b'//', b'_Static_assert(', b'static_assert(')))


def host(case, cwd, flag):
    text = host_output(case, cwd, flag)
    return text.replace(b'.dylib', b'.so') if sys.platform == 'darwin' else text


def host_output(case, cwd, flag):
    thread = flag == '--sanitize=thread'
    dest = case.work / (case.name + ('-library-thread' if thread else '-library'))
    dest.mkdir()
    source = (cwd / case.target).resolve()
    code, out, err = case.build(dest, source, source, [flag], release=True, env=case.env)
    if code < 0:
        raise ValueError(f'library build interrupted ({code})')
    case.reject_blocked('build', code, err)
    if re.search(rb'ERROR: (?:Address|Leak)Sanitizer|AddressSanitizer:DEADLYSIGNAL|(?:WARNING|FATAL): ThreadSanitizer|: runtime error: ', out + b'\n' + err):
        raise ValueError(f'sanitizer fault during library build: {out + err!r}')
    products = sorted(dest.iterdir())
    shown = b'\nlibrary: ' + (b'--sanitize=thread\n' if thread else b'')
    shown += (' '.join(p.name for p in products) or '(no file)').encode() + b'\n'
    header = next((p for p in products if p.suffix == '.h'), None)
    if code or not header:
        if code != 1 and (code or products or out):
            raise ValueError('library build did not produce a header')
        return shown + streams((code, out, err), case.env)
    text = header.read_bytes()
    archive = dest / f'lib{header.stem}.a'
    if not thread:
        static = symbols(archive, '-g')
        dynamic = (symbols(archive.with_suffix('.dylib'), '-g') if sys.platform == 'darwin'
                   else symbols(archive.with_suffix('.so'), '-D'))
        functions = header_functions(text)
        if static != dynamic or static != functions:
            raise ValueError(f'library symbols disagree: {static}, {dynamic}, header: {functions}')
        shown += header.name.encode() + b':\n' + quoted(text, case.env) + b'symbols: ' + b' '.join(static) + b'\n'
    link = re.search(rb'^// Link ' + re.escape(archive.name.encode()) + rb' with ([^\n]*?), or ', text, re.M)
    if not link:
        raise ValueError('missing link instructions in header')
    cc = case.env.get('CC', '').split()
    if thread or not cc or not re.fullmatch(r'clang(?:-\d+)?', Path(cc[0]).name):
        cc = ['clang']
    flags = (['-fsanitize=thread'] if thread else ['-fsanitize=address,undefined,bounds,float-cast-overflow',
                                                  '-fno-sanitize=object-size', '-fno-sanitize-recover=all'])
    exe = dest / 'host'
    code, out, err = command([*cc, *flags, '-fno-omit-frame-pointer', '-I', dest, 'host.c', archive,
                              *link[1].decode().split(), '-o', exe, '-Wall', '-Wextra', '-Werror'], cwd, case.env)
    if code:
        raise ValueError(f'host.c failed to compile: {out + err!r}')
    env = {'ASAN_OPTIONS': 'abort_on_error=0', **case.env}
    if not thread:
        asan_snapshot(env)
    code, out, err = command([exe], cwd, env)
    # A C host can deliberately provoke a panic at the library boundary.
    if code < 0 and code != -signal.SIGABRT:
        raise ValueError(f'host interrupted ({code})')
    return shown + b'host:\n' + streams((code, out, sanitizer(err)), case.env)
