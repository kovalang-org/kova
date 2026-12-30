#!/usr/bin/env python3
"""Check the layout of the runtime and of the compiler's own C: what differs by OS stays in `os/`, by processor in `arch/`.

The runtime, `lib/runtime/`:

- Outside `os/`, a file includes only the C standard's headers (and the compiler's
  `<sanitizer/...>`), names no OS and makes no system call: the OS reaches it through `os/sys.h`.
- An OS's name (`__linux__`, `__APPLE__`, `_WIN32`, ...) appears only in that OS's directory, never
  in `os/posix/`, and in `prelude.h`, which picks each OS's files; a Linux header, `syscall(` or a path of Linux's own file systems (`"/proc`,
  `"/sys`, in a string) only in `os/linux/`; a macOS header (`<mach-o/dyld.h>`, `<sys/event.h>`) only
  in `os/darwin/`.
- Only `os/` names a way that tasks wait, as `KOVA_INTERNAL_IO_EPOLL`; the rest asks whether they suspend,
  `KOVA_TASKS_SUSPEND`, and what does that supplies the names `os/sys.h` lists.
- Outside `arch/`, no assembly, no processor intrinsics and none of their headers.
- A `*_test.c`, a host program of its own around a runtime file, may include system headers.
- Only `object.c`, `prelude.h` and Windows' `support.c`, an object of its own, include runtime
  files (`#include "..."`), by their paths from the runtime's directory, which the system-C route
  flattens (`runtime_source` in src/build_package_c.kova).
- Each entry native code calls that a system's files define is in `os/absent/` too, with the same parameters, for
  a system that lacks its subject: no C names it, so neither the compiler nor the linker misses it there. What
  `core/` asks of a system they do miss (`tools/runtime_conformance.py`). `os/absent/` answers nothing else, and
  each in the file its subject has in the systems, so that any of them can be absent apart.
- All of `core/` compiles over `os/sys.h` alone, making no code, for Windows on x86-64 and arm64 and for
  WebAssembly of 32 and 64 bits without threads: as a program's runtime, as a library's and each with
  tasks that share a thread. So it names nothing of a system's, and `runtime_portable.c` may define and declare
  only names of the runtime's own. It leaves a function to the system only by declaring it in `os/sys.h`, or, for
  the real half of a subject a system may lack (`kova_real_*`), beside the subject. And it makes no 64-bit value a
  32-bit size without a cast, but in the files of `WIDE_SIZES`. This needs `clang`; without one the run says that
  it left it out. `os/absent/` is read there too.
- There the entries are also held to the compiler's table (`runtime_entries.py`). On x86-64 Windows generated code has
  a calling convention that C there doesn't (`KOVA_ABI` in `os/sys.h`), so an entry without it is refused, and so is a
  pointer to generated code whose type lacks it, as an entry's parameter or in a record it reads. A `c fn` of `std`'s
  is called as C's own functions are, without it.
- An entry the compiler takes for C that never runs generated code (`is_plain_c` in src/core/runtime_names.kova) reaches
  no switch of tasks and no call through a pointer but the panic's, after which nothing resumes: a caller on arm64 keeps
  floats in v8 to v15 across it, which generated code doesn't preserve. The calls are Clang's reading of `object.c`,
  for each way tasks wait and with traces, in which a function whose address is taken counts as called.

The compiler's calls to the system, `src/host/` and `src/hosted/`, are laid out so too, each with one file that picks a
system's, `host.c` and `hosted.c`. The rules on an OS's names, headers, calls and paths are the same. There `core/` may
include `<errno.h>`, as the C library's numbers are what `host.h` gives, `os/`'s files hold what assembly they need, and a
`*.test.c` or `*.test.h` may name a system. That file includes each file of `core/` and `os/`.
Clang reads `core/` and `os/absent/` over `os/sys.h` for Windows on x86-64 and arm64, and then the whole with Windows' files.

Comments are skipped, and string literals but for the Linux paths. Exit status 1 lists each line that
breaks a rule.
"""

from concurrent.futures import ThreadPoolExecutor
import itertools
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile

import build_runtime
import build_windows
import runtime_entries

ROOT = Path(__file__).resolve().parents[1]
RUNTIME = ROOT / 'lib/runtime'
PORTABLE = Path('tools/runtime_portable.c')
# The paths it reads, from the repository root: `test.py fast` runs it after a change to one.
READS = (r'(?:lib/runtime/|src/host(?:ed)?/.*\.[ch]$|tools/(?:runtime_portable\.c|(?:build_runtime|build_windows|runtime_entries)\.py)$|vendor/runtime/|'
         r'src/(?:core/runtime(?:_names)?|mir/emit\w*)\.kova$)')

# The compiler's C that calls the system: each directory, and its file that picks a system's.
COMPILER = {'src/host': 'host.c', 'src/hosted': 'hosted.c'}

# The C standard's headers but `errno.h` and `signal.h`, whose numbers are the system's.
STANDARD = {
    'assert.h', 'complex.h', 'ctype.h', 'fenv.h', 'float.h', 'inttypes.h', 'iso646.h',
    'limits.h', 'locale.h', 'math.h', 'setjmp.h', 'stdalign.h', 'stdarg.h',
    'stdatomic.h', 'stdbool.h', 'stddef.h', 'stdint.h', 'stdio.h', 'stdlib.h', 'stdnoreturn.h',
    'string.h', 'tgmath.h', 'time.h', 'uchar.h', 'wchar.h', 'wctype.h',
}
# Each OS's predefined macros, and the directory under `os/` allowed to test them.
OS_MACROS = {
    'linux': ('__linux__', '__linux', 'linux', '__gnu_linux__'),
    'android': ('__ANDROID__', '__BIONIC__'),
    'darwin': ('__APPLE__', '__MACH__'),
    'windows': ('_WIN32', '_WIN64', '__CYGWIN__', '__MINGW32__', '__MINGW64__'),
    'bsd': ('__FreeBSD__', '__NetBSD__', '__OpenBSD__', '__DragonFly__'),
}
LINUX_HEADERS = re.compile(r'(?:linux|asm|asm-generic)/|sys/(?:epoll|eventfd|syscall|prctl|vfs|statfs|sysmacros|'
                           r'signalfd|timerfd|inotify|fanotify|personality|sendfile|auxv|memfd)\.h$|'
                           r'(?:malloc|features|pty)\.h$')
DARWIN_HEADERS = re.compile(r'(?:CommonCrypto|mach|mach-o|malloc|os|libkern|dispatch)/|sys/event\.h$|crt_externs\.h$|libproc\.h$')
# A processor's intrinsics and its own headers: `<immintrin.h>`, `<arm_neon.h>`, `<cpuid.h>`.
ARCH_HEADERS = re.compile(r'\w*intrin\.h$|arm_(?:neon|acle|sve)\.h$|cpuid\.h$')
ASM = re.compile(r'\b__asm__\b|\basm\s*(?:volatile\s*)?\(|\b__builtin_ia32_\w+|\b_mm\d*_\w+|\b__m(?:64|128|256|512)\w*')
INCLUDE = re.compile(r'^\s*#\s*include\s*([<"])([^>"]+)[>"]')
SYSCALL = re.compile(r'\bsyscall\s*\(')
TRANSPORT = re.compile(r'epoll|\bKOVA_INTERNAL_IO_', re.I)
LINUX_PATH = re.compile(r'"/(?:proc|sys)(?:/|")')
ROOT_FILES = {'object.c', 'prelude.h', 'os/windows/support.c'}
# The files of a system whose subject has another's name.
SUBJECT = {**{name: 'files' for name in ('access', 'fslock', 'paths', 'testdata')}, 'roots': 'net'}
DEFINED = re.compile(r'^KOVA_(RT|SYS|FN) ([^;{}]*?\b(kova_\w+)\([^;{}]*\)) \{', re.M)
# How `core/` is read where the system isn't POSIX: what each build of the runtime defines.
READINGS = (
    ('-DKOVA_TRACE', '-DKOVA_LINK_CHECKED_HEAP'),
    ('-DKOVA_LIBRARY', '-DKOVA_BUNDLED_HEAP'),
    ('-DKOVA_TRACE', '-DKOVA_TASKS_SUSPEND', '-DKOVA_BUNDLED_HEAP'),
    ('-DKOVA_LIBRARY', '-DKOVA_TASKS_SUSPEND', '-DKOVA_BUNDLED_HEAP'),
)
# The `core/` files that still make a 64-bit count a size without a cast, which cuts it where a size has 32 bits.
WIDE_SIZES = {'sim.h'}
# A name the source of those readings defines or declares.
GIVEN = re.compile(r'^\s*#\s*define\s+(\w+)|^(?!\s*#)[^(;\n]*?\b(\w+)\s*(?:\[[^;\n]*)?[(;]', re.M)
# The real half of a subject a system may lack, declared in the subject's own file of `core/` (`os/sys.h`).
REAL = re.compile(r"'kova_(?:walk_)?real_")
DIAGNOSTIC = re.compile(r'^(.+?):(\d+):\d+: (?:fatal )?(error|warning): (.*)$', re.M)


def code(text, strings=False):
    """`text` with comments blanked, and string literals unless `strings`, line breaks kept."""
    def blank(m):
        s = m.group(0)
        if s.startswith('"') or s.startswith("'"):
            return s if strings else s[0] + ' ' * (len(s) - 2) + s[-1]
        return re.sub(r'[^\n]', ' ', s)
    return re.sub(r'//[^\n]*|/\*.*?\*/|"(?:\\.|[^"\\\n])*"|\'(?:\\.|[^\'\\\n])*\'', blank, text, flags=re.S)


def check(rel, text, lists=None):
    """The rules `rel`, a path from the runtime's directory, breaks: (line, message) pairs. With `lists`, it is from a
    directory of the compiler's C, and `lists` the file there that picks a system's."""
    picks, includers = (lists, {lists}) if lists else ('prelude.h', ROOT_FILES)
    parts = rel.split('/')
    in_os = parts[0] == 'os'
    os_name = parts[1] if in_os and len(parts) > 2 else None
    in_arch = parts[0] == 'arch'
    # A test of its own (`find_test.c`) is a host program around a runtime file.
    test = rel.endswith('_test.c')
    found = []
    for n, (line, with_strings) in enumerate(zip(code(text).splitlines(), code(text, strings=True).splitlines()), 1):
        m = INCLUDE.match(line)
        if m:
            quoted, header = m.group(1) == '"', m.group(2)
            if quoted:
                if rel not in includers and not test:
                    only = lists or 'object.c, prelude.h and support.c'
                    found.append((n, f'#include "{header}": only {only} include{"s" if lists else " runtime"} files'))
                continue
            if LINUX_HEADERS.match(header) and os_name != 'linux':
                found.append((n, f'<{header}> is Linux\'s: only os/linux/ includes it'))
            elif DARWIN_HEADERS.match(header) and os_name != 'darwin':
                found.append((n, f'<{header}> is macOS\'s: only os/darwin/ includes it'))
            elif ARCH_HEADERS.match(header):
                if not in_arch:
                    found.append((n, f'<{header}> is a processor\'s: only arch/ includes it'))
            elif (not in_os and not test and header not in STANDARD and not header.startswith('sanitizer/')
                  and not (lists and header == 'errno.h')):
                found.append((n, f'<{header}> is the system\'s: include it in os/ and reach it through os/sys.h'))
            continue
        for os, macros in OS_MACROS.items():
            for macro in macros:
                if re.search(rf'\b{macro}\b', line) and os_name != os and rel != picks:
                    found.append((n, f'{macro} names an OS: only os/{os}/ may test it'))
        if SYSCALL.search(line) and os_name != 'linux':
            found.append((n, 'syscall( is Linux\'s: only os/linux/ makes one, behind os/sys.h'))
        if TRANSPORT.search(line) and not in_os:
            found.append((n, 'epoll is os/\'s: outside it ask for KOVA_TASKS_SUSPEND, or call what os/sys.h declares'))
        if LINUX_PATH.search(with_strings) and os_name != 'linux':
            found.append((n, '/proc and /sys are Linux\'s: only os/linux/ names them, behind os/sys.h'))
        if ASM.search(line) and not in_arch and not (lists and in_os):
            found.append((n, 'assembly or a processor intrinsic: only arch/ has them'))
    return found


def absent(files):
    """What `os/absent/` lacks or has wrong, by `files`, each header's text by its path from the runtime's directory."""
    systems, answers = [], {}
    for rel, text in files.items():
        if rel.startswith('os/'):
            for kind, signature, name in DEFINED.findall(code(text)):
                if rel.startswith('os/absent/'):
                    answers[name] = rel, ' '.join(signature.split())
                else:
                    systems.append((name, rel, kind, ' '.join(signature.split())))
    found = []
    for name, rel, kind, signature in systems:
        stem = Path(rel).stem
        file = f'os/absent/{SUBJECT.get(stem, stem)}.h'
        if name not in answers:
            if kind == 'RT':
                found.append(f'{rel}: a system without its subject needs an answer from {name}: define it in {file} too')
            continue
        where, answer = answers[name]
        if where != file:
            found.append(f'{where}: {rel} defines {name}, so its answer belongs in {file}')
        if kind == 'RT' and answer != signature:
            found.append(f'{where}: {name} must have the parameters it has in {rel}: {signature}')
    names = {name for name, *_ in systems}
    return found + [f'{rel}: no system defines {name}: delete it' for name, (rel, _) in answers.items() if name not in names]


def portable_commands(scratch):
    """Unpack the kits once for all readings of the runtime in this directory."""
    # The C standard's headers: the Windows kit's, and for WebAssembly musl's, whose integer types
    # are x86-64's, so Clang's own `stdint.h` and `limits.h` come first and alone (`-ffreestanding`).
    # `__STRICT_ANSI__` keeps musl's from declaring POSIX's names too.
    windows = build_windows.unpack(scratch)
    musl = ('include/x86_64-linux-musl', 'include/generic-musl')
    with tarfile.open(ROOT / build_runtime.bundle(build_runtime.TARGET)) as archive:
        archive.extractall(scratch, filter='data', members=[m for m in archive if m.name.removeprefix('./').startswith(musl)])
    commands = {triple: build_windows.cc(windows, triple) for triple in build_windows.TRIPLES}
    for triple in ('wasm32-unknown-unknown', 'wasm64-unknown-unknown'):
        commands[triple] = ['clang', '--no-default-config', f'--target={triple}', '-msimd128', '-ffreestanding', '-nostdinc',
                            '-D__STRICT_ANSI__', '-isystem', build_windows.resource_headers(),
                            *(a for d in musl for a in ('-isystem', Path(scratch) / d))]
    return commands


def portable(scratch, source=PORTABLE):
    """What Clang says against `source`, which reads `core/` on each system that isn't POSIX."""
    given = [name for names in GIVEN.findall(code((ROOT / source).read_text(encoding='utf-8'))) for name in names if name]
    if foreign := [name for name in given if not name.lower().startswith('kova_')]:
        return [f'{source}: gives `core/` the name `{name}`, which isn\'t the runtime\'s: put what it is for behind os/sys.h'
                for name in foreign]
    commands = portable_commands(scratch)
    entries, table = runtime_entries.flag(scratch), Path(scratch).resolve() / runtime_entries.HEADER

    def read(job):
        n, (triple, reading) = job
        files = Path(scratch) / f'{n}.d'
        done = subprocess.run([*map(str, commands[triple]), *reading, '-std=gnu11', '-fsyntax-only', '-MD', '-MF', files,
                               '-ferror-limit=0', '-Wall', '-Wextra', '-Werror',
                               '-Wshorten-64-to-32', '-Wno-error=shorten-64-to-32',
                               '-Wundefined-internal', '-Wno-error=undefined-internal', '-Wno-unused-function', entries, '-Ilib/runtime', source],
                              cwd=ROOT, env=build_runtime.C_ENV, capture_output=True, text=True)
        said = [(path, int(line), kind, text) for path, line, kind, text in DIAGNOSTIC.findall(done.stderr)]
        if done.returncode != 0 and not any(kind == 'error' for _, _, kind, _ in said):
            raise RuntimeError(f'{triple}: clang failed\n{done.stderr}')
        return triple, said, set(re.findall(r'lib/runtime/((?:core|os/absent)/\S+)', files.read_text())) if files.exists() else set()

    jobs = [(triple, reading) for triple in commands for reading in READINGS]
    with ThreadPoolExecutor(4) as pool:
        readings = list(pool.map(read, enumerate(jobs)))
    refused, wide = {}, set()
    for triple, said, _ in readings:
        for path, line, kind, text in said:
            cut = '-Wshorten-64-to-32' in text
            if cut:
                wide.add(Path(path).name)
            # Each system's own files define the interface's functions, and no others.
            missing = '-Wundefined-internal' in text and not path.endswith('os/sys.h') and not REAL.search(text)
            if path == str(table):
                path = table.name
            if kind == 'error' or missing or cut and Path(path).name not in WIDE_SIZES:
                refused.setdefault(f"{path}:{line}: {text}", {})[triple] = None
    found = [f'{what} ({", ".join(triples)})' for what, triples in refused.items()]
    if found:
        if any(what.startswith(table.name) for what in refused):
            found.append(f'{table.name} declares the entries by the table in {runtime_entries.TABLE}, with KOVA_ABI on each and on each '
                         'pointer to generated code: make the runtime\'s own the same')
        # A reading that stopped early says nothing of what is unused.
        if any('-Wshorten-64-to-32' not in what and not what.startswith(table.name) for what in refused):
            found.append(f'{source} reads `core/` where the system isn\'t POSIX: take what it lacks there from os/sys.h')
        if any('-Wshorten-64-to-32' in what for what in refused):
            found.append('a size has 32 bits on wasm32: keep a 64-bit count in a `uint64_t`, or cast one that always fits a size')
        return found
    found += [f'core/{name} no longer cuts a 64-bit count: take it out of WIDE_SIZES' for name in sorted(WIDE_SIZES - wide)]
    known = {p.relative_to(RUNTIME).as_posix() for folder in ('core', 'os/absent') for p in (RUNTIME / folder).glob('*.h')}
    found += [f'{name}: no reading includes it, so {source} should'
              for name in sorted(known - set.union(*(files for _, _, files in readings)))]
    return found


def unlisted(sources, lists):
    """The files of `core/` and `os/` that `lists` leaves out, by `sources`, each file's text by its path."""
    included = {m[2] for line in sources[lists].splitlines() if (m := INCLUDE.match(line))}
    return [rel for rel in sources if rel.startswith(('core/', 'os/')) and rel not in included]


def compiler_portable(scratch, directory, lists):
    """What Clang says against a directory of the compiler's C on Windows: `core/` and `os/absent/` over the interface
    alone, and the whole, which has to define all that the interface declares: only a link would tell."""
    windows = Path(scratch) / 'windows/include'
    if not windows.exists():
        windows = build_windows.unpack(scratch)
    absent = sorted(p.name for p in (ROOT / directory / 'os/absent').glob('*.h'))
    alone = ''.join(f'#include "{file}"\n' for file in (lists, *(f'os/absent/{name}' for name in absent)))
    declared = re.findall(r'^\w[^(/]*\b(kovac_host\w*)\(', (ROOT / directory / lists).with_suffix('.h').read_text(), re.M)
    refused = {}
    for triple, (source, how) in itertools.product(build_windows.TRIPLES, (
            (alone, ['-DKOVA_INTERFACE_ONLY', '-fsyntax-only']), (f'#include "{lists}"\n', ['-S', '-emit-llvm', '-o', '-']))):
        done = subprocess.run([*map(str, build_windows.cc(windows, triple)), *how, '-std=gnu11',
                               '-ferror-limit=0', '-Wall', '-Wextra', '-Werror', '-Wshorten-64-to-32', '-Wundefined-internal',
                               '-Wno-error=undefined-internal', '-Wno-unused-function', '-Wno-unknown-warning-option',
                               '-Wno-unterminated-string-initialization', f'-I{directory}', '-x', 'c', '-'],
                              input=source, cwd=ROOT, env=build_runtime.C_ENV, capture_output=True, text=True)
        said = [f'{path}:{line}: {text}' for path, line, _, text in DIAGNOSTIC.findall(done.stderr)
                if not ('-Wundefined-internal' in text and path.endswith('os/sys.h'))]
        if done.returncode != 0 and not said:
            raise RuntimeError(f'{triple}: clang failed\n{done.stderr}')
        if source != alone and done.returncode == 0:
            defined = set(re.findall(r'^define .*?@(\w+)\(', done.stdout, re.M))
            said += [f'{directory}/os/windows/ lacks `{name}`' for name in declared if name not in defined]
        for what in said:
            refused.setdefault(what, {})[triple] = True
    found = [f'{what} ({", ".join(triples)})' for what, triples in refused.items()]
    return found + [f'{directory}/{lists} reads `core/` where the system isn\'t POSIX: take what it lacks there from os/sys.h'] * bool(found)


def plain_entries(names):
    """The runtime's own entries that `is_plain_c` names, from the compiler's source, by name."""
    body = re.search(r'pub fn is_plain_c\(k: u32\) bool \{\n    return k <= (\d+) \|\| k == RUNTIME_ALLOC\n\}', names)
    if body is None:
        raise SystemExit(f'{__file__}: can\'t read `is_plain_c` in {runtime_entries.NAMES} any more')
    spelled = {int(k): name for k, name in re.findall(r'^        (\d+) => return "(\w+)"$', names, re.M)}
    table = (ROOT / runtime_entries.TABLE).read_text(encoding='utf-8')
    alloc = int(re.search(r'const RUNTIME_ALLOC: u32 = (\d+)$', table, re.M)[1])
    return {spelled[k] for k in [*range(int(body[1]) + 1), alloc] if spelled.get(k, '').startswith('kova_')}


def runs_code(entries, ir):
    """For each function of `ir`, LLVM's text, that switches tasks or calls through a pointer, how one of `entries`
    reaches it; and the functions `ir` defines."""
    names, indirect = {}, {'kova_fiber_swap_raw'}
    for name, body in re.findall(r'^define [^\n]*?@([\w.$]+)\([^\n]*\{\n(.*?)^\}', ir, re.M | re.S):
        names[name] = re.findall(r'@([\w.$]+)', body)
        if re.search(r'\b(?:call|invoke)\b[^\n@]*?%[\w.]+\(', body):
            indirect.add(name)
    # A panic ends the process: its pointer is to the runtime's own C, and no caller resumes.
    indirect.discard('kova_panic_line')
    found = {}
    for entry in sorted(entries & names.keys()):
        paths = {entry: (entry,)}
        for name in (work := [entry]):
            if name in indirect:
                found.setdefault(name, paths[name])
            for to in names.get(name, ()):
                if to not in paths:
                    paths[to] = (*paths[name], to)
                    work.append(to)
    return found, names.keys()


def plain_c():
    """What breaks the rule on `is_plain_c`'s entries."""
    entries = plain_entries((ROOT / runtime_entries.NAMES).read_text(encoding='utf-8'))
    messages, defined = [], set()
    for flags in build_runtime.BACKENDS.values() if sys.platform == 'linux' else [[]]:
        done = subprocess.run(['clang', '-std=gnu11', '-w', '-O0', '-DKOVA_TRACE=1', *flags, '-S', '-emit-llvm', RUNTIME / 'object.c',
                               '-o', '-'], cwd=ROOT, capture_output=True, text=True)
        if done.returncode != 0:
            raise RuntimeError(f'{RUNTIME / "object.c"}: clang failed\n{done.stderr}')
        found, names = runs_code(entries, done.stdout)
        defined |= names
        messages += [f'{runtime_entries.NAMES}: `is_plain_c` has `{path[0]}`, which can run generated code: {" → ".join(path)}'
                     for path in found.values()]
    messages += [f'{runtime_entries.NAMES}: `is_plain_c` has `{name}`, which object.c doesn\'t define' for name in sorted(entries - defined)]
    return sorted(set(messages))


def main():
    failures = 0
    files = sorted(p for p in RUNTIME.rglob('*') if p.is_file() and p.suffix in ('.c', '.h'))
    for path in files:
        rel = path.relative_to(RUNTIME).as_posix()
        for n, message in check(rel, path.read_text(encoding='utf-8')):
            print(f'lib/runtime/{rel}:{n}: {message}')
            failures += 1
    for message in absent({p.relative_to(RUNTIME).as_posix(): p.read_text(encoding='utf-8') for p in files if p.suffix == '.h'}):
        print(f'lib/runtime/{message}')
        failures += 1
    count = len(files)
    for directory, lists in COMPILER.items():
        paths = [p for p in (ROOT / directory).rglob('*') if p.suffix in ('.c', '.h') and '.test.' not in p.name]
        sources = {p.relative_to(ROOT / directory).as_posix(): p.read_text(encoding='utf-8') for p in sorted(paths)}
        count += len(sources)
        for rel, text in sources.items():
            for n, message in check(rel, text, lists):
                print(f'{directory}/{rel}:{n}: {message}')
                failures += 1
        for rel in unlisted(sources, lists):
            print(f'{directory}/{rel}: {directory}/{lists} doesn\'t include it, so nothing does: list it or delete it')
            failures += 1
    if shutil.which('clang'):
        with tempfile.TemporaryDirectory(prefix='kova-layout-') as scratch:
            read = portable(scratch)
            for directory, lists in COMPILER.items():
                read += compiler_portable(scratch, directory, lists)
            for message in read + plain_c():
                print(message)
                failures += 1
    else:
        print('runtime layout: no `clang` on the PATH, so core/ is not read for Windows and WebAssembly, nor the calls of plain entries')
    print(f'runtime layout: {count} files, {failures} violation{"" if failures == 1 else "s"}')
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
