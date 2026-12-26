"""What `kova` runs a program for Windows with where there is no Windows (`KOVA_INTERNAL_RUNNER`): it notes the run, or gives
back what the program did on Windows.

  windows_relay.py note|answer STORE PROGRAM [ARG...]

A lane runs its cases twice (windows_cases.py). In the first pass each run is noted in STORE, the program by the hash of its
bytes, and ends well with no output. Windows then runs them all. In the second pass the case is built again, the same program
with the same arguments and environment finds the result of its run, and this writes and ends as it did, so the case is judged
as on any other target.

A run starts in a copy of the folder it is started in here, with its own `$TMPDIR` unless commands of the same
program meet or read a file from there. `head` closes a pipe, and scripted interrupts become console events.

In STORE: `programs/HASH.exe`, `folders/HASH/` (what a run starts in), `noted/KEY` (a run as windows_run.py takes it) and
`results/KEY` (as it gives it).
"""

import base64
import hashlib
import json
import os
from pathlib import Path
import shutil
import signal
import stat
import sys

# What a program that dies of a fault or a panic ends with, and the signal that is elsewhere.
SIGNALS = {
    0xc0000409: signal.SIGABRT,  # STATUS_STACK_BUFFER_OVERRUN: a panic, or C's abort()
    0xc0000005: signal.SIGSEGV,  # STATUS_ACCESS_VIOLATION
    0xc00000fd: signal.SIGSEGV,  # STATUS_STACK_OVERFLOW
    0xc000001d: signal.SIGILL,  # STATUS_ILLEGAL_INSTRUCTION
    0xc0000094: signal.SIGFPE,  # STATUS_INTEGER_DIVIDE_BY_ZERO
    0xc000014b: signal.SIGPIPE,  # STATUS_PIPE_BROKEN
}
# Set for every command of a case (case_files.py), or by the shell: no program is given them for what it does.
OURS = ('GIT_', 'KOVA_INTERNAL_', 'KOVA_TEST_', 'XDG_CACHE_HOME', 'TMPDIR', 'LC_ALL', 'LIBRARY_PATH', 'ASAN_OPTIONS', 'PWD', 'OLDPWD',
        'SHLVL', 'INVOCATION_ID', '_')


def taken(program, arguments, before):
    """The run as Windows gets it, and the file here that takes a panic's note, if the test expects one."""
    with open(program, 'rb') as f:
        name = hashlib.file_digest(f, 'sha256').hexdigest()[:40]
    note, arguments = None, list(arguments)
    executable = os.path.basename(program).removesuffix('.exe')
    if executable == 'tests':  # A test's place, its seed, the panic's note, its `testdata`.
        if len(arguments) > 2 and arguments[2]:
            note, arguments[2] = arguments[2], ''
        if len(arguments) > 3 and arguments[3]:
            arguments[3] = os.path.relpath(arguments[3])
    # The directory a case gets for its files is another in each pass.
    steady = {k: v.replace(os.environ['TMPDIR'], '$TMPDIR') for k, v in os.environ.items()}
    environment = {k: v for k, v in steady.items() if before.get(k) != v and not k.startswith(OURS)}
    return dict(program=f'{name}.exe', name=executable, environment=environment,
                arguments=[a.replace(os.environ['TMPDIR'], '$TMPDIR') for a in arguments], note=note is not None,
                started_in=os.path.basename(os.getcwd()), case=case(), stdin=given()), note


def write(path, data):
    """Whole or not at all: two cases may write the same file."""
    if not os.path.exists(path):
        with open(f'{path}.{os.getpid()}', 'wb') as f:
            f.write(data)
        os.rename(f.name, path)


def case():
    """Which case this is a run of: a package's tests start in a folder of it."""
    here = Path.cwd()
    return next((at.name for at in (here, *here.parents) if (at / 'expected.txt').exists()), here.name)


def given():
    """Standard input, where the case gives a file for it."""
    if stat.S_ISREG(os.fstat(0).st_mode):
        with open(0, 'rb', closefd=False) as f:
            return base64.b64encode(f.read()).decode()
    return None


def folder(store):
    """Keeps the working directory's files, and gives the name they are kept by."""
    files = []
    links = {}
    for path in sorted(Path().rglob('*')):
        if path.parts[0] == 'kova-out':
            continue
        if path.is_symlink():
            if 'testdata' in path.parts and not os.path.isabs(os.readlink(path)) and path.resolve().is_relative_to(Path.cwd()):
                links[str(path)] = [os.readlink(path), path.is_dir()]
        elif path.is_file():
            files.append(path)
    found = hashlib.sha256()
    for path in files:
        found.update(f'{path}\0{path.stat().st_size}\0'.encode() + path.read_bytes())
    name = found.hexdigest()[:40]
    if store and not os.path.exists(f'{store}/folders/{name}'):
        made = Path(f'{store}/folders/{name}.{os.getpid()}')
        made.mkdir()
        for path in files:
            (made / path).parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(path, made / path)
        try:
            made.rename(f'{store}/folders/{name}')
        except OSError:
            if not (Path(store) / 'folders' / name).is_dir():
                raise
            shutil.rmtree(made)  # another case was first
    return name, links


def here(text):
    """What a program wrote, with this pass's directory in it."""
    return base64.b64decode(text, validate=True).replace(b'$TMPDIR', os.environ['TMPDIR'].encode())


def main(what, store, program, *arguments):
    with open(f'{store}/environment', encoding='utf-8') as f:
        run, note = taken(program, arguments, json.load(f))
    run.update(json.loads(os.environ.get('KOVA_INTERNAL_REDIRECTS', '{}')))
    run['folder'], links = folder(store if what == 'note' else None)
    if links:
        run['links'] = links
    noted = json.dumps(run, sort_keys=True).encode()
    key = hashlib.sha256(noted).hexdigest()[:40]
    if what == 'note':
        with open(program, 'rb') as f:
            write(f'{store}/programs/{run["program"]}', f.read())
        write(f'{store}/noted/{key}', noted)
        return 0
    try:
        with open(f'{store}/results/{key}', encoding='utf-8') as f:
            result = json.load(f)
    except FileNotFoundError:
        Path(store, 'missing', key).write_text(run['case'])
        print('Windows ran no such program with these arguments: is it another build?', file=sys.stderr)
        return 70
    for stream, name in ((sys.stdout, 'stdout'), (sys.stderr, 'stderr')):
        stream.buffer.write(here(result[name]))
        stream.buffer.flush()
    if note and result['note'] is not None:
        with open(note, 'wb') as f:
            f.write(here(result['note']))
    code = result['exit']
    if code == 0xc000013a and run.get('events') and not result['notes']:  # STATUS_CONTROL_C_EXIT
        event = getattr(signal, run['events'][0])
        signal.signal(event, signal.SIG_DFL)
        os.kill(os.getpid(), event)
    if result['notes'] or code not in SIGNALS and code > 255:
        print(f'on Windows: {"; ".join(result["notes"]) or f"exit 0x{code:08x}"}', file=sys.stderr)
        return 70
    if code in SIGNALS:
        signal.signal(SIGNALS[code], signal.SIG_DFL)
        os.kill(os.getpid(), SIGNALS[code])
    return code


if __name__ == '__main__':
    sys.exit(main(*sys.argv[1:]))
