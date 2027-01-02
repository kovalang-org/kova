#!/usr/bin/env python3
"""Build Linux native assets or a standalone x86-64 written development runtime. See vendor/runtime/VENDOR.md."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from functools import partial
import hashlib
import json
import os
import platform
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tarfile
import tempfile
import tomllib

import runtime_entries

ROOT = Path(__file__).resolve().parents[1]
TARGET = 'x86_64-linux-musl'
ARM = 'aarch64-linux-musl'
PINS = {
    TARGET: 'c18603917776159cd8c6235842b1c7f1d196f46a7eced41845dc78b5d5f0ae3b',
    ARM: 'b113c7de33cd1c28e92ffe2478779b8d7801d8da303c38f418db0837db2651d7',
}
WRITER = Path('tools/runtime_index.kova')
RELEASE = ['-O2', '-fno-optimize-sibling-calls']
# A development trace may start at a fault anywhere in the runtime, so each function makes its frame first: a leaf too,
# which arm64 leaves without one by default, and never only on the path that calls (shrink-wrapping).
FRAMES = ['-fno-omit-frame-pointer', '-mno-omit-leaf-frame-pointer', '-mllvm', '-enable-shrink-wrap=false']
MODES = {'dev': [*RELEASE, *FRAMES], 'release': RELEASE}
BACKENDS = {'': ['-DKOVA_INTERNAL_IO_AUTO=1'], '-threads': []}
BROWSER = 'browser-wasm'
# What every browser since 2023 runs (Safari 16.4 was the last), and no thread, no 64-bit memory and no exception.
BROWSER_CPU = ['--target=wasm32-unknown-unknown', '-mcpu=mvp', '-mbulk-memory', '-msign-ext', '-mnontrapping-fptoint',
               '-mmutable-globals', '-msimd128']
BROWSER_MODES = {'dev': ['-O2', '-DKOVA_TRACE=1'], 'release': ['-Os', '-DKOVA_PLAIN_HEAP=1']}
# Don't let the host include paths needed to link the writer leak into target C.
C_ENV = dict(PATH=os.environ['PATH'], LC_ALL='C', SOURCE_DATE_EPOCH='0')
if os.name == 'nt':
    # Clang writes the preprocessed assembly to a temporary file. Windows has no /tmp.
    C_ENV['TMP'] = tempfile.gettempdir()


def digest(path):
    with path.open('rb') as f:
        return hashlib.file_digest(f, 'sha256').hexdigest()


def files(root):
    # Fail on unreadable directories and links to untracked subtrees.
    for path in sorted(root.iterdir()):
        if path.is_file():
            yield path
        elif path.is_dir() and not path.is_symlink():
            yield from files(path)
        else:
            raise SystemExit(f'unsupported runtime input: {path}')


def tree(root):
    return {str(path.relative_to(root)): digest(path) for path in files(root)}


def bundle(triple):
    return Path(f'vendor/runtime/{triple}.tar.xz')


def writer_inputs():
    # Hash and stage the same files of the compiler's package: all but its commands.
    if 'deps' in tomllib.loads(Path('kova.toml').read_text()):
        raise ValueError('the index writer is built without dependencies')
    yield Path('kova.toml')
    yield Path('c.h')
    yield from files(Path('src'))


def identity(headers):
    if digest(bundle(TARGET)) != PINS[TARGET]:
        raise SystemExit(f'wrong SHA-256: {bundle(TARGET)}')
    # Cover the C include closure and the index writer's package, including new files.
    # Use logical names, never checkout paths or the executable built from these inputs.
    inputs = {name: tree(Path(name)) for name in ('lib/runtime', 'lib/std', 'vendor/mimalloc')}
    for path in (Path('tools/build_runtime.py'), WRITER, *writer_inputs()):
        inputs[str(path)] = digest(path)
    # The writer links the bootstrap kit. Preserve search order but not its location.
    for name in ('CPATH', 'LIBRARY_PATH'):
        paths = os.environ.get(name, '').split(os.pathsep)
        if not all(Path(p).is_absolute() for p in paths):
            raise SystemExit(f'set {name} to absolute bootstrap kit directories')
        inputs[name] = [tree(Path(p)) for p in paths]
    # The writer must use the std sources paired with the bootstrap std image.
    std = Path(os.environ.get('KOVA_SELFHOST_STD_SOURCE', ''))
    if not std.is_absolute():
        raise SystemExit('set KOVA_SELFHOST_STD_SOURCE to the absolute bootstrap std directory')
    inputs['writer-std'] = tree(std)
    inputs['target'] = PINS[TARGET]
    inputs['clang-headers'] = tree(headers)
    for tool in ('clang', 'ar', 'wasm-ld'):
        exe = shutil.which(tool)
        if not exe:
            raise SystemExit(f'{tool} not found on PATH')
        inputs[tool] = digest(Path(exe))
    return hashlib.sha256(json.dumps(inputs, sort_keys=True).encode()).hexdigest()


def variants(full):
    for mode, optimization in MODES.items():
        trace = ['-DKOVA_TRACE=1'] if mode == 'dev' else []
        for suffix, backend in BACKENDS.items():
            yield f'runtime-{mode}{suffix}', optimization + trace + backend
            if not full:  # The standalone kit needs only development with automatic I/O.
                return


def parallel(work):
    """Calls each function of WORK, as many at once as there are CPUs, at most 6: a C compile here peaks at
    about 200 MB, and other builds may share the machine. The results keep WORK's order."""
    with ThreadPoolExecutor(min(6, os.cpu_count())) as pool:
        return list(pool.map(lambda call: call(), work))


def build_c(runtime, obj, headers, *, host_linker=None, cross=False):
    full = cross or host_linker is not None
    for triple in PINS if full else (TARGET,):
        if digest(bundle(triple)) != PINS[triple]:
            raise ValueError(f'wrong runtime bundle digest: {triple}')
        with tarfile.open(bundle(triple)) as archive:
            archive.extractall(runtime, filter='data')
        build_musl(runtime, obj, headers, triple, host_linker, full)
    if full:
        build_browser(runtime / BROWSER, obj, headers)


def browser_cc(headers):
    """Clang for a page, whose C library is the runtime's own few functions."""
    return ['clang', '--no-default-config', *BROWSER_CPU, '-nostdinc', '-isystem', headers, '-isystem',
            'lib/runtime/os/browser/libc', '-std=gnu11', '-fvisibility=hidden', '-ffunction-sections', '-fdata-sections',
            '-ffp-contract=off', '-fno-math-errno', '-ffile-prefix-map=lib/=',
            # It has no `puts`, `putchar` or `fwrite` for Clang to turn these into.
            '-fno-builtin-printf', '-fno-builtin-fprintf']


def build_browser(target, obj, headers):
    """Relocatable objects, each of which the linker reads whole: no archive, and no index. The runtime for each mode,
    and `std`'s C, the same for both, as Linux's is."""
    target.mkdir()
    cc = browser_cc(headers)
    objects, work = std_objects(obj / BROWSER, cc)
    parallel([partial(run_c, *cc, runtime_entries.flag(obj), *flags, '-c', 'lib/runtime/object.c', '-o',
                      target / f'runtime-{mode}.o') for mode, flags in BROWSER_MODES.items()] + work)
    join_std(objects, target / 'std.o')
    for script in ('library.mjs', 'calls.mjs', 'browser.mjs', 'tasks.mjs', 'script.mjs', 'console.mjs', 'run.mjs', 'test.mjs', 'trace.mjs'):
        shutil.copyfile(Path('lib/runtime/os/browser') / script, target / script)


def std_objects(obj, cc):
    """The objects of `std`'s C for a page, which go into the directory OBJ, and what to call to compile them."""
    std, sources, dirs = std_c()
    obj.mkdir(parents=True, exist_ok=True)
    objects, work = [], []
    for source in sources:
        if source.suffix == '.c':  # The assembly is x86-64's.
            objects.append(obj / f'{len(objects)}.o')
            # HACL*'s `#warning` says that it wipes a secret by volatile writes here.
            work.append(partial(run_c, *cc, '-O2', '-Wno-#warnings', *dirs, '-include',
                                std / source.parts[0] / f'{source.parts[0]}_names.h', '-c', std / source,
                                '-o', objects[-1]))
    return objects, work


def browser_linker():
    linker = 'wasm-ld'
    if sys.platform == 'darwin' and not shutil.which(linker):
        # Homebrew's lld can be keg-only, including a versioned installation.
        choices = sorted(Path('/opt/homebrew/opt').glob('lld*/bin/wasm-ld'))
        if not choices:
            raise ValueError('install wasm-ld to build the browser runtime: brew install lld')
        linker = choices[0]
    return linker


def join_std(objects, output):
    run_c(browser_linker(), '-r', '--fatal-warnings', *objects, '-o', output)
    output.chmod(0o644)  # `wasm-ld` makes it executable, as if it were a program.


def run_c(*command):
    subprocess.run(command, check=True, env=C_ENV)


def host_arch():
    arch = platform.machine()
    if sys.platform != 'linux' or f'{arch}-linux-musl' not in PINS:
        raise ValueError(f'unsupported native runtime host: {sys.platform} {arch}')
    return arch


def baseline(arch):
    # Baseline ARMv8 atomics, with no calls to an external libgcc dispatcher.
    return {'aarch64': ['-march=armv8-a', '-mno-outline-atomics'], 'x86_64': ['-march=x86-64']}[arch]


def musl_cc(runtime, headers, triple):
    arch = triple.split('-')[0]
    cc = ['clang', '--no-default-config', f'--target={triple}', '-nostdinc', '-isystem', headers, *baseline(arch)]
    linux = 'aarch64-linux-any' if triple == ARM else 'x86-linux-any'
    for name in (triple, 'generic-musl', linux, 'any-linux-any'):
        cc.extend(['-isystem', runtime / 'include' / name])
    cc.extend(['-fno-pic', '-fno-pie', '-ffunction-sections', '-fdata-sections', '-ffile-prefix-map=lib/='])
    return cc


def std_c():
    """The directory of `std`, its C sources there, and the flags that find what they include."""
    std = Path('lib/std')
    sources = [Path(s) for s in tomllib.loads((std / 'kova.toml').read_text())['c']['sources']]
    return std, sources, dict.fromkeys(f'-I{std / d}' for s in sources for d in (s.parent, s.parts[0]))


def fresh_tls(data, at, kind):
    # Match the whole local-exec sequence in arch/*/cpu.h, including
    # register operands. The only compiler choice is the output register.
    if kind == 'R_X86_64_TPOFF32':
        # mov %fs:0, reg; lea offset(reg), reg. r12 needs a SIB byte.
        for r in range(16):
            low, high = r % 8, r // 8
            mov = bytes([0x64, 0x48 + 4 * high, 0x8b, 4 + 8 * low, 0x25]) + bytes(4)
            lea = bytes([0x48 + 5 * high, 0x8d, 0x80 + 9 * low])
            if data.endswith(mov + lea + (b'\x24' if low == 4 else b''), 0, at):
                return True
    if kind in ('R_AARCH64_TLSLE_ADD_TPREL_HI12', 'R_AARCH64_TLSLE_ADD_TPREL_LO12_NC'):
        # mrs reg, tpidr_el0; add hi12; add lo12.
        start = at - (4 if kind.endswith('_HI12') else 8)
        r = data[start] & 31
        return struct.unpack_from('<III', data, start) == (0xd53bd040 + r, 0x91400000 + 33 * r, 0x91000000 + 33 * r)
    return False


def check_fiber_tls(path, *, pic=False, movable=False):
    # Every local-exec address must start with a fresh thread pointer, not
    # one kept across a call. In PIC, and for libc's errno on both paths,
    # only the out-of-line accessor may resolve the thread-local address.
    data = None if pic else path.read_bytes()
    listing = subprocess.check_output(['readelf', '-WSr', path], text=True, env=C_ENV)
    offsets, seen = {}, set()
    for line in listing.splitlines():
        if line.lstrip().startswith('[') and ' PROGBITS ' in line:
            fields = line.split(']', 1)[1].split()
            offsets[fields[0]] = int(fields[3], 16)
            continue
        if line.startswith('Relocation section '):
            section = line.split("'")[1].removeprefix('.rela')
            continue
        fields = line.split()
        if len(fields) < 5:
            continue
        kind, symbol = fields[2], fields[4]
        if symbol == '__errno_location':
            fresh = section == '.text.kova_errno_here'
        elif 'TPOFF' in kind or 'TLS' in kind:
            if pic:
                fresh = section == f'.text.{symbol}_here'
            else:
                fresh = fresh_tls(data, offsets[section] + int(fields[0], 16), kind)
        else:
            continue
        if not fresh:
            raise ValueError(f'{path}: {section} may reuse a thread-local address: {line}')
        seen.add(symbol)
    required = {'kova_state', '__errno_location'}
    if movable:
        required.update(('kova_cpu_carrier', 'kova_io_disk_calls', 'kova_stack_asked', 'kova_me', 'kova_caller'))
    if not required <= seen:
        raise ValueError(f'{path}: missing thread-local relocations for the fiber runtime')


def build_musl(runtime, obj, headers, triple, host_linker, full):
    target = runtime / triple
    cc = [*musl_cc(runtime, headers, triple), '-c']
    common = ['-fvisibility=hidden', '-pthread', '-fstack-clash-protection', '-ffp-contract=off', '-fno-math-errno']

    def compile_one(source, output, flags):
        path = obj / triple / output
        path.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([*cc, *flags, source, '-o', path], check=True, env=C_ENV)
        return path

    base = [*common, '-std=gnu11', '-Wno-psabi', runtime_entries.flag(obj)]
    std, sources, dirs = std_c()
    # Preserve manifest order and distinct objects with the same basename.
    flags = [*common, '-O2', '-fno-optimize-sibling-calls', *dirs, '-include']
    # The largest first: the rest fill the other CPUs meanwhile.
    objects = [('heap', 'vendor/mimalloc/src/static.c', 'kova-heap.o', [
        '-O2', '-Ivendor/mimalloc/include', '-DMI_KOVA_LAZY_INIT=1', '-ftls-model=local-exec',
        '-DMI_MALLOC_OVERRIDE', '-DMI_SKIP_COLLECT_ON_EXIT=1', '-DNDEBUG'])]
    for name, variant in variants(full):
        # Only the built-in linker uses this archive. A program with its own C
        # uses the host object or, when cross-compiling, builds from source.
        options = [*base, *variant, '-DKOVA_BUNDLED_HEAP=1']
        if triple == TARGET and name == 'runtime-release':
            options.append('-DKOVA_CPU_FIBERS=1')
        objects.append((name, 'lib/runtime/object.c', f'{name}/object.o', options))
    objects += [('std', std / s, Path('std') / s.with_suffix('.o'),
                 [*flags, std / s.parts[0] / f'{s.parts[0]}_names.h']) for s in sources]
    archives = {}
    for (name, *_), path in zip(objects, parallel([partial(compile_one, *args) for _, *args in objects])):
        if sys.platform == 'linux' and name in ('runtime-dev', 'runtime-release'):
            check_fiber_tls(path, movable=triple == TARGET and name == 'runtime-release')
        archives.setdefault(name, []).append(path)
    for name, paths in archives.items():
        subprocess.run(['ar', 'rcsD', target / f'libkova-{name}.a', *paths], check=True, env=C_ENV)
    shutil.copyfile('vendor/mimalloc/LICENSE', target / 'mimalloc-LICENSE')

    if host_linker and triple == f'{host_arch()}-linux-musl':
        build_host(runtime, obj, base, std, sources, flags, host_linker)


def build_host(runtime, obj, base, std, sources, flags, host_linker):
    # The system link and the in-memory loader need the same PIC runtime.
    # Its allocator is private, never a replacement for the host's malloc.
    arch = host_arch()
    gnu = runtime / f'{arch}-linux-gnu'
    gnu.mkdir()
    (runtime / 'std').mkdir()

    def clang(*args):
        subprocess.run(['clang', '--no-default-config', *baseline(arch), '-fPIC', '-ffile-prefix-map=lib/=',
                        '-ffunction-sections', '-fdata-sections', *args], env=C_ENV, check=True)

    heap = obj / 'private.o'
    clang('-O2', '-fvisibility=hidden', '-Ivendor/mimalloc/include', '-include', 'vendor/mimalloc/kova_names.h',
          '-DNDEBUG', '-DMI_KOVA_LOCAL_THP=1', '-c', 'vendor/mimalloc/src/static.c', '-o', heap)

    def shared(name, *inputs):
        clang('-shared', f'--ld-path={host_linker}', *inputs, '-pthread', '-Wl,--no-as-needed', '-lm',
              '-o', runtime / f'lib{name}.so')

    def private(name, *options):
        combined, host = gnu / f'{name}.o', obj / f'{name}.o'
        clang(*base, *options, '-DKOVA_LINK_PRIVATE_HEAP=1', '-c', 'lib/runtime/object.c', '-o', host)
        if name in ('kova-runtime-dev', 'kova-runtime-release'):
            check_fiber_tls(host, pic=True)
        subprocess.run([host_linker, '-r', host, heap, '-o', combined], env=C_ENV, check=True)
        return combined

    def runtime_shared(name, variant):
        shared(name, private(name, *variant))

    def module_shared(module):
        exports = obj / f'{module}.map'
        exports.write_text(f'{{ global: kova_{module}_*; local: *; }};\n')
        clang('-shared', f'--ld-path={host_linker}', *flags, std / module / f'{module}_names.h',
              *(std / s for s in sources if s.parts[0] == module),
              f'-Wl,--version-script={exports}', '-o', runtime / 'std' / f'{module}.so')

    work = [partial(module_shared, module) for module in dict.fromkeys(s.parts[0] for s in sources)]
    # Libraries always use threads and never trace frames, even in development.
    work += [partial(private, f'kova-runtime-{mode}-threads-library', *optimization, '-DKOVA_LIBRARY=1')
             for mode, optimization in MODES.items()]
    for runtime_name, variant in variants(True):
        name = f'kova-{runtime_name}'
        # The checked shared runtime switches heaps at start-up. The checked
        # system link uses checking from the first allocation. Neither links mimalloc.
        work += [partial(runtime_shared, name, variant),
                 partial(shared, name + '-checked', *base, *variant, 'lib/runtime/object.c'),
                 partial(clang, *base, *variant, '-DKOVA_LINK_CHECKED_HEAP=1', '-c', 'lib/runtime/object.c',
                         '-o', gnu / f'{name}-checked.o')]
    parallel(work)


def build_index_writer(work, kova, env):
    # Compile a command in the compiler package without modifying the checkout.
    for path in writer_inputs():
        dest = work / 'compiler' / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(path, dest)
    command = work / 'compiler/cmd/runtime_index'
    command.mkdir(parents=True)
    shutil.copyfile(WRITER, command / 'main.kova')
    subprocess.run([kova, 'build', f'--out-dir={work}', 'compiler/cmd/runtime_index'],
                   cwd=work, env=env, check=True, stdout=sys.stderr)


def write_index(work, kova, stage, stamp, *, full=False):
    build_index_writer(work, kova, os.environ.copy())
    subprocess.run([work / 'runtime_index', stage, stamp, 'full' if full else 'dev'], check=True)
    verify_indexes(stage, stamp, full)


def verify_indexes(stage, stamp, full):
    for triple in PINS if full else (TARGET,):
        for name, _ in variants(full):
            verify_index(stage / 'kova-runtime' / triple / f'{name}.idx', stamp)


def verify_index(index, stamp):
    with index.open('rb') as f:
        if f.read(8) != b'KOVARIX\x03' or f.read(32).hex() != stamp:
            raise SystemExit(f'wrong runtime identity in {index}')


def build(out, kova, headers, stamp):
    if out.exists():
        raise SystemExit(f'expected a new output directory: {out}')
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent) as tmp:
        work = Path(tmp)
        stage = work / 'install'
        runtime = stage / 'kova-runtime'
        build_c(runtime, work / 'obj', headers)
        write_index(work, kova, stage, stamp)
        if identity(headers) != stamp:
            raise SystemExit('runtime inputs changed during build')
        receipt = {'identity': stamp, 'files': tree(runtime)}
        (stage / 'runtime.json').write_text(json.dumps(receipt, indent=2) + '\n')
        stage.rename(out)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('out', type=Path, help='bin directory to create or verify')
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument('--kova', type=Path, help='bootstrap compiler with its build environment set')
    mode.add_argument('--verify', action='store_true', help='check against current sources and toolchain')
    args = parser.parse_args()
    out = args.out.resolve()
    kova = args.kova.resolve() if args.kova else None
    os.chdir(ROOT)
    resource = subprocess.check_output(['clang', '--no-default-config', '-print-resource-dir'], env=C_ENV, text=True)
    headers = Path(resource.strip()) / 'include'
    stamp = identity(headers)
    if args.verify:
        receipt = json.loads((out / 'runtime.json').read_text())
        if receipt != {'identity': stamp, 'files': tree(out / 'kova-runtime')}:
            raise SystemExit('stale or mixed runtime: rebuild in a fresh directory')
    else:
        build(out, kova, headers, stamp)
    print(stamp)


if __name__ == '__main__':
    main()
