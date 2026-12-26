#!/usr/bin/env python3
"""Build the runtime, its private heap and `std`'s C for Windows on x86-64 and arm64, on any host with Clang and LLD, and
check them.

  tools/build_windows.py OUT               # a new directory: OUT/<triple>/libkova-*.a, and OUT/check.exe
  tools/build_windows.py --check           # the same in a scratch directory
  tools/build_windows.py --install KOVA    # the same, and the selected archives put beside KOVA
  tools/build_windows.py --headers LIB OUT # the pinned headers again: vendor/runtime/VENDOR.md

The objects are for the `windows-msvc` triples, compiled against mingw-w64's headers: `cc` says why both. Linux and macOS releases
carry the x86-64 archives for `kova build --target=windows-x86_64`. The Clang on the PATH builds them,
and each version writes other bytes: a build prints
which it was, and the checks are of what that one wrote. For a release that is the Clang of its container
(tools/release/Containerfile.linux-x86_64).

Four things break in such a build with no message from the compiler or the linker, so `check_archives` and
`check_image` look for each: a function without unwind tables, or whose tables a link drops; mimalloc's thread
callbacks lost or out of order; a name of mimalloc's or a vendored library's left visible; a call that only
Microsoft's `vcruntime` or a newer Windows answers. The selected archives (`--target=windows-arm64` or the default
`windows-x86_64`) are linked into `windows_check.c`'s program by `lld-link`, and that image is checked here.
OUT/check.exe also runs on Windows, where it exits 0 if all works.
"""

import argparse
from functools import cache, partial
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import tomllib

import build_runtime
from build_runtime import C_ENV, ROOT
import runtime_conformance
import runtime_entries


class Target:
    """One Windows processor as Clang, MinGW, LLD and the installed compiler name it."""

    def __init__(self, name, arch, machine):
        self.name = name
        self.triple = f'{arch}-pc-windows-msvc'
        self.mingw = f'{arch}-w64-mingw32'
        self.machine = f'/machine:{machine}'
        self.runtime = f'{arch}-windows'


DEFAULT = Target('windows-x86_64', 'x86_64', 'x64')
TARGETS = {t.name: t for t in (DEFAULT, Target('windows-arm64', 'aarch64', 'arm64'))}
X64, ARM64 = TRIPLES = tuple(t.triple for t in TARGETS.values())
KIT = Path('vendor/runtime/windows-headers.tar.xz')
KIT_SHA256 = '6bf0460f02d91b89799c4ba71ad9655e7b53128086d4e41bf9368f5c8fac1808'
CHECK, TLS = Path('tools/windows_check.c'), Path('tools/windows_tls.c')
# The runtime's shared part and its flag, which `runtime_layout.py` has Clang read for Windows.
RUNTIME_READ = (Path('tools/runtime_portable.c'), ['-Ilib/runtime'])
# The paths it reads, from the repository root: `test.py fast` runs it after a change to one.
READS = (r'(?:lib/runtime/|lib/std/(?:.*\.(?:c|h|S|inc)|kova\.toml)$|vendor/mimalloc/|vendor/runtime/windows-headers|'
         r'src/(?:link/dlls|core/runtime(?:_names)?|mir/emit\w*)\.kova$|'
         r'tools/(?:(?:build_runtime|runtime_conformance|runtime_entries)\.py|windows_(?:check|library|tls)\.c)$)')

# The table Kova's linker imports from.
DLLS = Path('src/link/dlls.kova')


def read_dlls(text):
    """The names of each DLL's functions in the linker's table, by DLL."""
    rows = re.findall(r'Dll\{\s*name: "([^"]+)",\s*functions: List<String>\.from\(\[([^\]]*)\]\)', text)
    dlls = {name: re.findall(r'"([^"]+)"', names) for name, names in rows}
    if not dlls or len(dlls) != text.count('name: "') or not all(dlls.values()):
        sys.exit(f'build_windows: {DLLS} isn\'t written as this reads it: a `Dll{{ name: "…", functions: '
                 'List<String>.from([…]) }` for each DLL')
    return dlls


# What the archives may leave undefined, by who answers. An x86-64 function a DLL gives is named plain or `__imp_`.
IMPORTS = read_dlls((ROOT / DLLS).read_text(encoding='utf-8'))
# What the check's own program needs beside them.
CHECK_IMPORTS = {
    'ucrtbase.dll': '_crt_atexit wcscmp',
    'kernel32.dll': '''
        CreateProcessW GetExitCodeProcess GetModuleFileNameW GetModuleHandleW
        RtlCaptureStackBackTrace''',
}
# Another's to define: the linker's, for lld-link `windows_tls.c`'s; the object writer's, the bounds of Kova's table of
# calls; and the program's.
GIVEN = {'_tls_index', '_tls_used', '__start_kova_pc', '__stop_kova_pc', 'main'}
# What `support.c` gives under the names C and Clang have for it, in an archive: a toolchain's own come before it.
SUPPORT = {'__chkstk', '__udivti3', '_fltused', 'fprintf', 'printf'}
# Vale's assembly, which carries no unwind tables. It calls nothing, so no exception or trace passes through it. Seven
# of its functions move the stack (`gcm*_opt`, `gctr*_bytes`, `compute_iv_stdcall`): at a fault inside one, Windows takes
# it for a function that doesn't, and a saved register for its return address, so a trace from there is wrong.
NO_UNWIND = ('vale_aesgcm.', 'vale_cpuid.')


def cc(headers, triple, clang='clang'):
    """Clang's command line for `triple`, with the unpacked kit at `headers`.

    The msvc triple gives the object format every Windows linker reads: with the gnu triple, a link in the style of
    Microsoft's drops all unwind tables, and Clang ignores the pragma that places mimalloc's callbacks. mingw-w64's
    headers don't parse as Microsoft's compiler, so the preprocessor alone is told that this is mingw's.
    """
    arch = triple.split('-')[0]
    return [clang, '--no-default-config', f'--target={triple}', '-nostdinc', '-isystem', resource_headers(clang),
            '-isystem', headers, '-U_MSC_VER', '-U_MSC_FULL_VER', '-U_MSC_BUILD', '-fgnuc-version=4.2.1',
            '-D__MINGW32__', '-D__MINGW64__', '-D__GXX_ABI_VERSION=1002', '-fms-extensions',
            '-D_UCRT', '-D_WIN32_WINNT=0x0a00', '-DWINVER=0x0a00', '-DWIN32_LEAN_AND_MEAN',
            '-march=x86-64' if arch == 'x86_64' else '-march=armv8-a',
            # Without it the object holds the time.
            '-mno-incremental-linker-compatible',
            '-ffunction-sections', '-fdata-sections', '-ffile-prefix-map=lib/=']


@cache
def resource_headers(clang='clang'):
    out = subprocess.check_output([clang, '--no-default-config', '-print-resource-dir'], env=C_ENV, text=True)
    return Path(out.strip()) / 'include'


def unpack(directory):
    """The kit's headers, unpacked in `directory`."""
    if not (ROOT / KIT).is_file():
        sys.exit(f'missing: {KIT}, the headers of Windows: `git checkout -- {KIT}`')
    if build_runtime.digest(ROOT / KIT) != KIT_SHA256:
        sys.exit(f'wrong SHA-256: {KIT}')
    with tarfile.open(ROOT / KIT) as archive:
        archive.extractall(directory, filter='data')
    return Path(directory) / 'windows/include'


def sources(triple, entries):
    """Each source with its flags, by archive, from the repository root. The flags are those of the other systems, and
    `entries` what holds the runtime to the compiler's table. A program's runtime comes in two modes, and a library's, which
    never traces: all with a thread for each task."""
    common = ['-O2', '-ffp-contract=off']
    runtime = [*common, *build_runtime.RELEASE, '-fno-math-errno', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-Ilib/runtime']
    # A trace on x86-64 walks by the unwind tables, which describe a function as it is.
    frames = [] if triple == X64 else build_runtime.FRAMES
    for name, flags in (('dev', ['-DKOVA_TRACE=1', *frames]), ('release', []), ('library', ['-DKOVA_LIBRARY=1'])):
        # Subjects that a system lacks leave some of `core/` without a caller.
        yield f'runtime-{name}', Path('lib/runtime/object.c'), [*runtime, *flags, '-Wno-unused-function', entries]
    yield 'support', Path('lib/runtime/os/windows/support.c'), runtime
    yield 'heap', Path('vendor/mimalloc/src/static.c'), [
        *common, '-DNDEBUG', '-DMI_SKIP_COLLECT_ON_EXIT=1', '-Ivendor/mimalloc/include',
        '-include', 'vendor/mimalloc/kova_names.h']
    std = Path('lib/std')
    paths = [Path(s) for s in tomllib.loads((ROOT / std / 'kova.toml').read_text(encoding='utf-8'))['c']['sources']]
    dirs = dict.fromkeys(f'-I{(std / d).as_posix()}' for s in paths for d in (s.parent, s.parts[0]))
    for s in paths:
        yield 'std', std / s, [*common, '-fno-optimize-sibling-calls', '-fno-math-errno', *dirs,
                               '-include', std / s.parts[0] / f'{s.parts[0]}_names.h']


def run(argv, **options):
    subprocess.run([a.as_posix() if isinstance(a, Path) else str(a) for a in argv], check=True, env=C_ENV, **options)


@cache
def linker():
    """`lld-link` beside the Clang on the PATH, where Ubuntu has it, or on the PATH."""
    return subprocess.run(['clang', '-print-prog-name=lld-link'], check=True, env=C_ENV, capture_output=True,
                          text=True).stdout.strip()


def lld_link(*argv, cwd, lld=None):
    run([*(lld or [linker()]), *argv], cwd=cwd)


def build(out, headers, triples=TRIPLES, *, clang='clang', lld=None):
    """OUT/<triple>/libkova-*.a. Their bytes don't depend on OUT."""
    jobs, archives = [], {}
    for triple in triples:
        command = cc(headers, triple, clang)
        entries = runtime_entries.flag(out / 'obj').replace('\\', '/')
        for archive, source, flags in sources(triple, entries):
            name = source.relative_to('lib/std') if archive == 'std' else Path(archive)
            obj = Path('obj', triple, archive, f'{name}.o')
            (out / obj).parent.mkdir(parents=True, exist_ok=True)
            jobs.append(partial(run, [*command, *flags, '-c', source, '-o', out / obj], cwd=ROOT))
            archives.setdefault(Path(triple, f'libkova-{archive}.a'), []).append(obj)
    build_runtime.parallel(jobs)
    for archive, objects in archives.items():
        (out / archive).parent.mkdir(exist_ok=True)
        lld_link('/lib', f'/out:{archive}', *objects, cwd=out, lld=lld)  # an index of COFF names, which not every `ar` writes
    return {triple: {name: [Coff(o, (out / o).read_bytes()) for o in objects]
                     for (t, name), objects in ((a.parts, o) for a, o in archives.items()) if t == triple}
            for triple in triples}


class Coff:
    """A COFF object's sections, and the names it defines and needs."""

    def __init__(self, path, data):
        self.path, self.data = str(path), data
        self.machine, count, self.time, symbols, symbol_count, optional, _ = struct.unpack_from('<HHIIIHH', data)
        strings = symbols + 18 * symbol_count

        def text(at):
            return data[at:data.index(b'\0', at)].decode()

        self.symbols = {}  # by index: name, value, section (from 1; 0 undefined), storage class
        self.sections = [None]
        self.parent = {}  # an associative COMDAT section's: the one it lives and dies with
        self.comdat = set()
        i = 0
        while i < symbol_count:
            at = symbols + 18 * i
            zero, offset = struct.unpack_from('<II', data, at)
            name = data[at:at + 8].rstrip(b'\0').decode() if zero else text(strings + offset)
            value, section, kind, storage, extra = struct.unpack_from('<IhHBB', data, at + 8)
            self.symbols[i] = (name, value, section, kind, storage)
            if storage == 3 and extra and value == 0 and section > 0:  # a section's own symbol
                selection = data[at + 18 + 14]
                if selection:
                    self.comdat.add(section)
                if selection == 5:
                    self.parent[section], = struct.unpack_from('<H', data, at + 18 + 12)
            i += 1 + extra
        for k in range(count):
            at = 20 + optional + 40 * k
            name = data[at:at + 8].rstrip(b'\0').decode()
            if name.startswith('/'):
                name = text(strings + int(name[1:]))
            size, start, relocations, _, number, _, flags = struct.unpack_from('<IIIIHHI', data, at + 16)
            if flags & 0x01000000 and number == 0xffff:
                raise ValueError(f'{path}: {name} has more relocations than this reads')
            targets = [struct.unpack_from('<IIH', data, relocations + 10 * r) for r in range(number)]
            body = data[start:start + size] if start and not flags & 0x80 else b''
            self.sections.append((name, body, targets))

    def external(self, defined):
        # A weak name has a definition to fall back on, and a common one, undefined with a size, is one.
        return {name for name, value, section, _, storage in self.symbols.values()
                if storage in (2, 105) and defined == (storage == 105 or section != 0 or value != 0)}

    def functions(self):
        """Each function's name, section and offset."""
        return [(name, section, value) for name, value, section, kind, _ in self.symbols.values()
                if kind == 0x20 and section > 0]

    def unwound(self):
        """Where each function with an unwind table starts, as section and offset."""
        for name, body, targets in self.sections[1:]:
            if name.split('$')[0] == '.pdata':
                row = 12 if self.machine == 0x8664 else 8
                for at, symbol, _ in targets:
                    if at % row == 0:
                        _, value, section, _, _ = self.symbols[symbol]
                        yield section, value + struct.unpack_from('<I', body, at)[0]

    def saves_xmm(self):
        """The functions with an unwind table by which they save an SSE register, as section and offset."""
        for name, body, targets in self.sections[1:] if self.machine == 0x8664 else ():
            if name.split('$')[0] != '.pdata':
                continue
            for (at, function, _), (info_at, info, _) in zip(targets[::3], targets[2::3]):
                _, value, section, _, _ = self.symbols[info]
                start = value + struct.unpack_from('<I', body, info_at)[0]
                count, = struct.unpack_from('B', self.sections[section][1], start + 2)
                codes = self.sections[section][1][start + 5:start + 5 + 2 * count:2]
                k = 0
                while k < count:
                    if codes[k] & 15 in (8, 9):
                        _, value, section, _, _ = self.symbols[function]
                        yield section, value + struct.unpack_from('<I', body, at)[0]
                        break
                    k += (1, 3 if codes[k] >> 4 else 2, 1, 1, 2, 3, 1, 3, 2, 3, 1)[codes[k] & 15]

    def needs_table(self, section, start):
        """Whether the function at `start` moves its stack: it starts by doing so, or its section holds a call."""
        _, body, targets = self.sections[section]
        if self.machine == 0x8664:
            return (re.match(rb'[\x53-\x57]|\x41[\x50-\x57]|\x48[\x81\x83]\xec', body[start:start + 3]) is not None
                    or any(at and (body[at - 1] == 0xe8 or body[at - 2:at] == b'\xff\x15') for at, _, _ in targets))
        words = struct.unpack(f'<{len(body) // 4}I', body[:len(body) & ~3])
        return any(word >> 26 == 0x25 or word & 0xfffffc1f == 0xd63f0000 for word in words)


def visible(names):
    """The names among `names` that another library's could meet: neither Kova's, `.weak.` in front for a weak one's
    fallback and `.refptr.` for its address, nor a constant's, named by its value."""
    return sorted(n for n in names if not re.match(r'(?:\.weak\.|\.refptr\.)?(?:kova_|__(?:start|stop)_kova_pc)|\?\?_C@|__(?:real|xmm|ymm)@', n))


def check_archives(archives):
    """What is wrong with one triple's objects, by archive."""
    objects = [o for members in archives.values() for o in members]
    defined = set().union(*(o.external(True) for o in objects))
    known = GIVEN.union(*IMPORTS.values())
    for o in objects:
        if o.time:
            yield f'{o.path}: holds the time it was made'
        allowed = SUPPORT if Path(o.path).stem == 'support' else set()
        if Path(o.path).stem in ('runtime-dev', 'runtime-release'):
            allowed = {'wmain'}  # MinGW's entry for a program with C
        if names := visible(o.external(True) - allowed):
            yield f'{o.path}: defines names that are not Kova\'s own: {" ".join(names)}'
        imports = known.union(DLL_HEAP.split()) if Path(o.path).stem == 'runtime-library' else known
        if names := sorted(n for n in o.external(False) - defined if n.removeprefix('__imp_') not in imports):
            yield f'{o.path}: needs names nothing is known to give: {" ".join(names)}'
        directives = b''.join(body for name, body, _ in o.sections[1:] if name == '.drectve').decode()
        if re.search(r'(?i)defaultlib', directives):
            yield f'{o.path}: asks for a library: {directives.strip()}'
        tables, exempt = set(o.unwound()), Path(o.path).name.startswith(NO_UNWIND)
        for name, section, start in o.functions():
            if not exempt and (section, start) not in tables and o.needs_table(section, start):
                yield f'{o.path}: {name} has no unwind table'
        # The runtime's entries keep System V's convention, by which those registers are the caller's to save. C that
        # Windows' covers has to, for what it calls of the other.
        saves = set(o.saves_xmm()) if Path(o.path).stem.startswith('runtime-') else set()
        for name, section, start in o.functions():
            if (section, start) in saves and name in o.external(True) - allowed:
                yield f'{o.path}: {name} is an entry and saves SSE registers: is it `KOVA_RT`?'
        for k, (name, _, targets) in enumerate(o.sections[1:], 1):
            if name.split('$')[0] == '.pdata' and targets:
                code = o.symbols[targets[0][1]][2]
                if code in o.comdat and o.parent.get(k) != code:
                    yield f'{o.path}: a link may drop the unwind table of {o.sections[code][0]} and keep the function'
    heap, = archives['libkova-heap.a']
    callbacks = {name: [heap.symbols[symbol][0] for _, symbol, _ in targets]
                 for name, _, targets in heap.sections[1:] if name.startswith('.CRT$')}
    if callbacks != CALLBACKS:
        yield f'{heap.path}: thread callbacks {callbacks}, expected {CALLBACKS}'
    directives = b''.join(body for name, body, _ in heap.sections[1:] if name == '.drectve').decode()
    kept = set(re.findall(r'(?i)/include:"?([^\s"]+)', directives))
    if kept != KEPT:
        yield f'{heap.path}: tells the linker to keep {sorted(kept)}, expected {sorted(KEPT)}'


# mimalloc's two entries in the table of functions Windows calls as a thread or the process starts and ends. A linker
# sorts the table by section name: the first must come before any other's, the second after.
CALLBACKS = {'.CRT$XLB': ['mi_win_main_attach'], '.CRT$XLY': ['mi_win_main_detach']}
KEPT = {'_tls_used', 'kova___mi_tls_callback_pre', 'kova___mi_tls_callback_post'}


# The archives that the check's program calls into. The runtime's own test is `lib/runtime/os/conformance_test.c`.
CHECKED = ('std', 'heap', 'support')


# The runtime's own tests, `lib/runtime/os/*_test.c` (tools/runtime_conformance.py), by the name of what is linked of
# each: its flags. Each is the runtime in a unit with the test, in both modes; a library's is a DLL, which
# `windows_library.c` loads.
SUITE_MODES = {'development': ['-DKOVA_TRACE=1'], 'release': []}
SUITE = ['-DKOVA_TEST_THREADS="os/windows/test_threads.h"', '-DKOVA_TEST_SYSTEM="os/windows/test.h"',
         '-DKOVA_TEST_FILES="os/windows/test_files.h"', '-DKOVA_TEST_STREAMS="os/windows/test_streams.h"',
         '-DKOVA_TEST_PROCESSES="os/windows/test_process.h"', '-DKOVA_TEST_NET="os/windows/test_net.h"',
         '-DKOVA_TEST_LIBRARY="os/windows/test_library.h"', '-DKOVA_TEST_NO_PIPES']
SUITES = ('conformance', 'stress', 'absent', 'library')
LIBRARY_HOST = Path('tools/windows_library.c')
DLL_HEAP = '_aligned_malloc _aligned_realloc _aligned_recalloc _aligned_free'
SUITE_IMPORTS = {
    'ucrtbase.dll': DLL_HEAP + '''
        __C_specific_handler _beginthreadex atof feclearexcept fegetround fesetround fflush fputc frexp ldexp nextafter
        _strnicmp remove setlocale strncmp strrchr strtoll''',
    'ws2_32.dll': 'gethostname htonl inet_pton socket',
    'kernel32.dll': '''
        AllocConsole AssignProcessToJobObject ClosePseudoConsole CopyFileW CreateDirectoryA CreateFileA CreateJobObjectW CreateNamedPipeA
        CreatePipe CreateProcessW CreatePseudoConsole DeviceIoControl ExitProcess FlsAlloc FlsSetValue FreeConsole
        GetActiveProcessorCount GetConsoleOutputCP GetCurrentProcessId GetExitCodeProcess GetFileAttributesA
        GetHandleInformation GetModuleFileNameA GetModuleFileNameW GetModuleHandleW GetProcAddress GetProcessHandleCount
        GetTempPathA GetTickCount64 InitializeProcThreadAttributeList K32GetPerformanceInfo K32GetProcessMemoryInfo
        LoadLibraryW OpenProcess PeekConsoleInputW PeekNamedPipe RaiseException RemoveDirectoryA ResizePseudoConsole
        RtlCaptureStackBackTrace RtlVirtualUnwind SetConsoleCtrlHandler SetCurrentDirectoryW SetEnvironmentVariableW
        SetHandleInformation SetInformationJobObject SetNamedPipeHandleState SetStdHandle UpdateProcThreadAttribute''',
}


def suite_flags(name, mode):
    """The flags of `lib/runtime/os/<name>_test.c`, less the entries' (`runtime_entries.py`)."""
    # Its names are its own, as a whole program's; what a system lacks leaves functions unused.
    return ['-O2', '-ffp-contract=off', '-fno-math-errno', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function',
            '-Ilib/runtime', *SUITE, *SUITE_MODES[mode]]


def read_suites(built, headers):
    """Has Clang read the suites for both processors: only the Windows lane builds them whole, for each target."""
    entries = runtime_entries.flag(built / 'obj')
    build_runtime.parallel([
        partial(run, [*cc(headers, triple), *suite_flags(name, 'development'), entries, '-fsyntax-only', f'lib/runtime/os/{name}_test.c'],
                cwd=ROOT) for triple in TRIPLES for name in SUITES])


def link_suites(built, headers, out, target):
    """The suites as OUT/<suite>_<mode>.exe, from the archives and the start-up file that `link_check` left in BUILT."""
    triple = target.triple
    scratch = built / 'obj/suites'
    scratch.mkdir()
    entries = runtime_entries.flag(built / 'obj')
    absent = scratch / 'absent'
    absent.mkdir()
    (absent / 'prelude.h').write_text(runtime_conformance.absent_prelude(), encoding='utf-8')
    shutil.copy(ROOT / 'lib/runtime/object.c', absent)
    jobs = []
    for mode in SUITE_MODES:
        for name in SUITES:
            first = [f'-I{absent}'] if name == 'absent' else []
            jobs.append(partial(run, [*cc(headers, triple), *first, *suite_flags(name, mode), entries, '-c',
                                      f'lib/runtime/os/{name}_test.c', '-o', scratch / f'{name}_{mode}.o'], cwd=ROOT))
        jobs.append(partial(run, [*cc(headers, triple), '-O2', '-Wall', '-Wextra', '-Werror', f'-DLIBRARY=L"library_{mode}.dll"',
                                  '-c', LIBRARY_HOST, '-o', scratch / f'host_{mode}.o'], cwd=ROOT))
    build_runtime.parallel(jobs)
    libraries = import_libraries(built, scratch, SUITE_IMPORTS, target)
    archives = [built / triple / f'libkova-{a}.a' for a in CHECKED]
    common = ['/nologo', '/nodefaultlib', '/opt:ref', '/opt:noicf', '/stack:8388608']
    tls = built / 'obj' / f'{TLS.stem}.o'
    for mode in SUITE_MODES:
        for name in SUITES:
            made = ['/dll', '/noentry', '/export:main'] if name == 'library' else ['/entry:kova_entry', '/subsystem:console']
            lld_link(*common, *made, f'/out:{out}/{name}_{mode}.{"dll" if name == "library" else "exe"}',
                     scratch / f'{name}_{mode}.o', tls, *archives, *libraries, cwd=scratch)
        lld_link(*common, '/entry:host_entry', '/subsystem:console', f'/out:{out}/library_{mode}.exe', scratch / f'host_{mode}.o',
                 *libraries, cwd=scratch)


def import_libraries(out, folder, more, target=DEFAULT, *, lld=None):
    """An import library in FOLDER for each DLL, of the functions in IMPORTS and in `more`."""
    libraries = []
    for dll, names in IMPORTS.items():
        definition = (folder / dll).with_suffix('.def')
        exports = '\n'.join(dict.fromkeys([*names, *more.get(dll, '').split()]))
        definition.write_text(f'LIBRARY {dll}\nEXPORTS\n{exports}\n')
        libraries.append(definition.with_suffix('.lib'))
        lld_link('/lib', target.machine, f'/def:{definition}', f'/out:{libraries[-1]}', cwd=out, lld=lld)
    return libraries


def link_check(out, headers, target):
    """OUT/check.exe and its map, by lld-link, from the archives and import libraries made of IMPORTS."""
    scratch = out / 'obj'
    triple = target.triple
    for source in (CHECK, TLS):
        # CaptureStackBackTrace follows the frame chain on arm64.
        run([*cc(headers, triple), '-O2', '-fno-omit-frame-pointer', '-Wall', '-Wextra', '-Werror',
             '-c', source, '-o', scratch / f'{source.stem}.o'], cwd=ROOT)
    libraries = import_libraries(out, scratch, CHECK_IMPORTS, target)
    lld_link('/nologo', '/nodefaultlib', '/entry:kova_entry', '/subsystem:console', '/opt:ref', '/opt:noicf',
             '/out:check.exe', '/map:obj/check.map', *(f'obj/{source.stem}.o' for source in (CHECK, TLS)),
             *(f'{triple}/libkova-{a}.a' for a in CHECKED), *libraries, cwd=out)
    return (out / 'check.exe').read_bytes(), (scratch / 'check.map').read_text()


class Image:
    """What a 64-bit PE executable tells the loader."""

    def __init__(self, data):
        pe, = struct.unpack_from('<I', data, 0x3c)
        machine, count = struct.unpack_from('<HH', data, pe + 4)
        optional_size, = struct.unpack_from('<H', data, pe + 20)
        optional = pe + 24
        self.base, = struct.unpack_from('<Q', data, optional + 24)
        directory = [struct.unpack_from('<II', data, optional + 112 + 8 * k) for k in range(16)]
        sections = [struct.unpack_from('<IIII', data, optional + optional_size + 40 * k + 8) for k in range(count)]

        def at(rva):
            return next(start + rva - address for _, address, raw, start in sections if address <= rva < address + raw)

        self.dlls = set()
        entry = directory[1][0] and at(directory[1][0])
        while entry and (name := struct.unpack_from('<I', data, entry + 12)[0]):
            start = at(name)
            self.dlls.add(data[start:data.index(b'\0', start)].decode())
            entry += 20
        rva, size = directory[3]
        row = 12 if machine == 0x8664 else 8
        self.unwound = {struct.unpack_from('<I', data, at(rva) + k)[0] for k in range(0, size, row)} if size else set()
        self.callbacks = []
        if directory[9][0]:
            table, = struct.unpack_from('<Q', data, at(directory[9][0]) + 24)
            entry = at(table - self.base)
            while address := struct.unpack_from('<Q', data, entry)[0]:
                self.callbacks.append(address - self.base)
                entry += 8


def check_image(image, map_text, archives):
    """What the linker lost of the archives in `image`, whose map is `map_text`."""
    placed = {}
    for name, address, obj in re.findall(r'^ [0-9a-f]{4}:[0-9a-f]{8} +(\S+) +([0-9a-f]{16}) .*?(\S+)$', map_text, re.M):
        placed[obj.rpartition(':')[2], name] = int(address, 16) - image.base
    kept = 0
    for archive, objects in archives.items():
        for o in objects:
            tables = set(o.unwound())
            for name, section, value in o.functions():
                address = placed.get((o.path, name)) or placed.get((Path(o.path).name, name))
                if address and (section, value) in tables:
                    kept += 1
                    if address not in image.unwound:
                        yield f'check.exe: the link dropped the unwind table of {name}'
    if kept < 100:
        yield f'check.exe: found only {kept} of the archives\' functions in the link\'s map'
    if not image.dlls <= set(IMPORTS):
        yield f'check.exe: loads {sorted(image.dlls)}, expected none but {sorted(IMPORTS)}'
    names = {address: name for (_, name), address in placed.items()}
    callbacks = [names.get(a, hex(a)) for a in image.callbacks]
    if callbacks != [name for names in CALLBACKS.values() for name in names]:
        yield f'check.exe: Windows would call {callbacks} for each thread'


def release(assets):
    """Build just the archives a release ships, before its runtime manifest is sealed."""
    with tempfile.TemporaryDirectory(dir=assets.parent) as tmp:
        out = Path(tmp)
        archives = build(out, unpack(out), (X64,))[X64]
        if errors := list(check_archives(archives)):
            raise ValueError('\n'.join(errors))
        for name, members in archives.items():
            data = (out / X64 / name).read_bytes()
            if any(obj.machine != 0x8664 or obj.data not in data for obj in members):
                raise ValueError(f'{name}: missing or foreign Windows object')
        (out / X64).rename(assets / 'x86_64-windows')


INSTALL = ('runtime-dev', 'runtime-release', 'runtime-library', 'std', 'heap', 'support')


def install(built, kova, target=DEFAULT):
    """The archives `host::windows_inputs` names, beside this compiler's own."""
    place = Path(kova).resolve(strict=True).parent / 'kova-runtime' / target.runtime
    place.mkdir(parents=True, exist_ok=True)
    for name in INSTALL:
        shutil.copyfile(built / target.triple / f'libkova-{name}.a', place / f'libkova-{name}.a')


def collect_headers(lib, out):
    """Copies to OUT the headers under `lib/libc/include/any-windows-any` of a Zig distribution that our C includes."""
    tree = lib.resolve() / 'libc/include/any-windows-any'
    found = set()
    for triple in TRIPLES:
        # What holds the runtime to the compiler's table includes no header.
        for source, flags in [*((s, f) for _, s, f in sources(triple, '-DKOVA_NO_ENTRIES')), (CHECK, []),
                              (LIBRARY_HOST, ['-DLIBRARY=L""']), RUNTIME_READ,
                              *((Path(f'lib/runtime/os/{name}_test.c'), [*suite_flags(name, mode), '-DKOVA_NO_ENTRIES'])
                                for name in SUITES for mode in SUITE_MODES)]:
            command = [str(a) for a in (*cc(tree, triple), *flags, '-M', source)]
            rule = subprocess.check_output(command, cwd=ROOT, env=C_ENV, text=True)
            found |= {Path(p).relative_to(tree) for p in rule.replace('\\\n', ' ').split() if p.startswith(f'{tree}/')}
    # GCC's, under the GPL with an exception; <windows.h> takes it as its neighbour, and Clang's where it is absent.
    found.discard(Path('stdarg.h'))
    if wrong := sorted(str(p) for p in found if b'General Public License' in (tree / p).read_bytes()):
        sys.exit(f'build_windows: under the GPL or LGPL, so not for the archive: {" ".join(wrong)}')
    for path in found:
        (out / path).parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(tree / path, out / path)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    what = parser.add_mutually_exclusive_group(required=True)
    what.add_argument('out', type=Path, nargs='?')
    what.add_argument('--check', action='store_true')
    what.add_argument('--install', type=Path, metavar='KOVA')
    what.add_argument('--headers', type=Path, nargs=2, metavar=('LIB', 'OUT'))
    parser.add_argument('--target', choices=TARGETS, default=DEFAULT.name)
    args = parser.parse_args()
    target = TARGETS[args.target]
    clang = shutil.which('clang')
    if not clang or not shutil.which(linker()):
        tool = 'lld-link' if clang else 'clang'
        sys.exit(f'build_windows: needs `{tool}` on the PATH (LLVM\'s, 18 or newer; packages `clang` and `lld`)')
    if args.headers:
        collect_headers(*args.headers)
        return 0
    print(subprocess.check_output(['clang', '--version'], env=C_ENV, text=True).splitlines()[0], flush=True)
    if args.out:
        args.out.mkdir()
    with tempfile.TemporaryDirectory(prefix='build-windows-') as tmp:
        out = args.out.resolve() if args.out else Path(tmp)
        headers = unpack(tmp)
        built = build(out, headers)
        wrong = [w for archives in built.values() for w in check_archives(archives)]
        if not wrong:
            image, map_text = link_check(out, headers, target)
            wrong = list(check_image(Image(image), map_text, built[target.triple]))
            read_suites(out, headers)
        if args.install and not wrong:
            install(out, args.install, target)
        shutil.rmtree(out / 'obj')
    if wrong:
        print('the C built for Windows is wrong:', *wrong, sep='\n  ', file=sys.stderr)
    return bool(wrong)


if __name__ == '__main__':
    sys.exit(main())
