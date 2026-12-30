"""Compares kova's idea of Android with the NDK's Clang, and reads the objects kova writes for it with the NDK's tools.

For each processor:
- the C reader defines the macros listed by the NDK's Clang except those excluded below. Compare simple integer
  values and type names, and check that the reader doesn't enable newer processor features;
- the object of a library, development and release, is position-independent, has no thread-local access of its own, and
  links into a shared library with `-z text` without the runtime or the package's C;
- its arm64 code is Armv8.0's, and on x86-64 a `long double` never goes by the x87 registers;
- thread-local data of a package's C is reached as a library opened at run time must;
- with the Android archives installed, both library products link for API 29 and 16 KiB pages."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parents[2] / 'tools'))
import build_android  # noqa: E402

TARGETS = {'android-arm64': 'aarch64-linux-android29', 'android-x86_64': 'x86_64-linux-android29'}
# Exclude compiler identity, builtins and code generation details the reader doesn't consistently provide.
UNREAD = re.compile(r'''__(
    clang\w* | llvm__ | GXX_ABI_VERSION | USER_LABEL_PREFIX__ | REGISTER_PREFIX__ | \w+_FMT\w__ | \w*ATOMIC_\w+ |
    FPCLASS_\w+ | (OPENCL_)?MEMORY_SCOPE_\w+ | GCC_(ASM|CON|DES|HAVE)\w+ | \w*FUNCTION_MULTI_VERSIONING\w* | \w+_NORM_MAX__ |
    GNUC_STDC_INLINE__ | CONSTANT_CFSTRINGS__ | OBJC_BOOL_IS_BOOL | PRAGMA_REDEFINE_EXTNAME | BIGGEST_ALIGNMENT__ |
    LLONG_WIDTH__ | POINTER_WIDTH__ | FP_FAST_FMAF?1? | FINITE_MATH_ONLY__ | NO_(INLINE|MATH_ERRNO|MATH_INLINES)(__)? |
    SSE2_MATH__ | (tune_)?k8(__)? | (PIC|PIE|pic|pie)__ | ARM_(FP16_ARGS|FP16_FORMAT_IEEE|NEON_SVE_BRIDGE|PCS_AAPCS64) |
    CLANG_\w+ )''', re.X)
# Its own values for every target, of a compiler's limits and of what C23 renamed.
OTHER_VALUE = re.compile(r'__(BITINT_MAXWIDTH__|BOOL_WIDTH__|\w+_HAS_(DENORM|INFINITY|QUIET_NAN)__)')
NUMBER = re.compile(r'\(?-?(0x[0-9a-fA-F]+|\d+)[uUlL]*\)?')
# Relocations of position-independent code and of data the loader can fill in. None is thread-local.
RELOCATIONS = {
    'android-arm64': {'CALL26', 'JUMP26', 'ADR_PREL_PG_HI21', 'ADD_ABS_LO12_NC', 'ADR_GOT_PAGE', 'LD64_GOT_LO12_NC',
                      'LDST8_ABS_LO12_NC', 'LDST16_ABS_LO12_NC', 'LDST32_ABS_LO12_NC', 'LDST64_ABS_LO12_NC',
                      'LDST128_ABS_LO12_NC', 'ABS64', 'PREL32', 'PREL64'},
    'android-x86_64': {'PC32', 'PLT32', 'GOTPCREL', 'GOTPCRELX', 'REX_GOTPCRELX', '64', 'PC64'},
}


def output(*command, **options):
    return subprocess.run(command, check=True, stdout=subprocess.PIPE, text=True, **options).stdout


def macros_agree(kova, tools, target, work):
    package = work / 'macros'
    (package / 'src').mkdir(parents=True)
    (package / 'kova.toml').write_text(f'name = "macros"\nversion = "0.1.0"\ntargets = ["{target}"]\n')
    (package / 'src/macros.kova').write_text('import c\n\npub fn read() i32 {\n    return c::READ\n}\n')
    header, compared = [], 0
    listed = output(*build_android.compiler(tools, TARGETS[target])[:-1], '-std=gnu11', '-E', '-dM', '-x', 'c', os.devnull)
    for name, value in re.findall(r'^#define (\w+)(?: (.*))?$', listed, re.M):
        if UNREAD.fullmatch(name):
            continue
        header += [f'#ifndef {name}', f'#error the reader lacks {name}, which is {value or "empty"}', '#endif']
        if NUMBER.fullmatch(value) and not OTHER_VALUE.fullmatch(name):
            header += [f'#if {name} != {value}', f'#error {name} is not {value}', '#endif']
        elif name.endswith('_TYPE__'):
            header.append(f'_Static_assert(__builtin_types_compatible_p({name}, {value}), "{name} is {value}");')
        else:
            continue
        compared += 1
    assert compared > 150, compared
    (package / 'c.h').write_text('\n'.join(header) + '\n#define READ 1\n')
    subprocess.run([kova, 'check', '--release', f'--target={target}'], cwd=package, check=True)
    return compared


def disassembled(tools, target, path):
    """The mnemonic of each instruction that runs, `<unknown>` for one the oldest processor of the target lacks. Text and
    tables lie between the functions' instructions, so this follows each symbol's code from its start by its branches."""
    features = ['--mattr=+v8a'] if target == 'android-arm64' else ['--x86-asm-syntax=intel']
    listed = output(tools / 'llvm-objdump', '-d', '--no-show-raw-insn', *features, path)
    code, starts = {}, []
    for start, at, name, operands in re.findall(r'^([0-9a-f]{16}) <|^\s*([0-9a-f]+):\s+(\S+)(.*)$', listed, re.M):
        if start:
            starts.append(int(start, 16))
        else:
            code[int(at, 16)] = (name, operands)
    order = sorted(code)
    after = dict(zip(order, order[1:]))
    reached, ahead = {}, starts
    while ahead:
        at = ahead.pop()
        while at in code and at not in reached:
            name, operands = reached[at] = code[at]
            to = re.search(r'0x([0-9a-f]+) <', operands)
            if to and name not in ('bl', 'call', 'adr', 'adrp', 'lea', 'mov'):
                ahead.append(int(to[1], 16))
            if name in ('b', 'br', 'ret', 'brk', 'udf', 'jmp', 'ud2', 'int3'):
                break
            at = after.get(at)
    if target == 'android-arm64':
        for at, (name, operands) in reached.items():
            assert not re.search(r'\b[wx]18\b', operands), f'{at:x}: {name}{operands}'
    return [name for name, _ in reached.values()], len(code)


def read_object(tools, target, path, work):
    relocations = output(tools / 'llvm-readelf', '-rW', path)
    prefix = 'R_AARCH64_' if target == 'android-arm64' else 'R_X86_64_'
    kinds = set(re.findall(rf'\b{prefix}(\w+)', relocations))
    assert kinds and kinds <= RELOCATIONS[target], kinds - RELOCATIONS[target]
    # The runtime and the package's C aren't in the object.
    linked = work / 'linked.so'
    subprocess.run([*build_android.compiler(tools, TARGETS[target]), '-shared', '-nostdlib', '-Wl,-z,text',
                    '-Wl,--unresolved-symbols=ignore-all', '-Wl,-z,max-page-size=16384', path, '-o', linked], check=True)
    headers = output(tools / 'llvm-readelf', '-lW', linked)
    loads = [int(line.split()[-1], 16) for line in headers.splitlines() if line.strip().startswith('LOAD ')]
    assert loads and min(loads) >= 16384, headers
    dynamic = output(tools / 'llvm-readelf', '-d', linked)
    assert 'TEXTREL' not in dynamic and 'STATIC_TLS' not in dynamic, dynamic
    exported = output(tools / 'llvm-nm', '-gj', '--defined-only', path).split()
    assert {'parts_pair', 'parts_words'} <= set(exported), exported
    names, listed = disassembled(tools, target, path)
    assert len(names) > 500 and len(names) > 0.7 * listed, (len(names), listed)
    assert '<unknown>' not in names, f'{names.count("<unknown>")} instructions newer than the oldest processor'
    if target == 'android-x86_64':
        assert not [m for m in names if m.startswith('f')], 'an x87 instruction'
    return len(names)


def oldest_is_enforced(tools, work):
    """The check above does see an instruction that is newer than Armv8.0."""
    source, made = work / 'newer.s', work / 'newer.o'
    source.write_text('ldadd x0, x1, [x2]\nsdot v0.4s, v1.16b, v2.16b\nfadd v0.8h, v1.8h, v2.8h\n')
    subprocess.run([*build_android.compiler(tools, TARGETS['android-arm64']), '-march=armv8.2-a+dotprod+fp16', '-c', source, '-o', made],
                   check=True)
    assert disassembled(tools, 'android-arm64', made)[0].count('<unknown>') == 3


def c_thread_locals(tools, target, work):
    """Of C as kova compiles a package's: a slot of the dynamic models, not one of the program's fixed block."""
    made = work / 'parts.o'
    subprocess.run([*build_android.compiler(tools, TARGETS[target]), '-O2', '-c', HERE / 'package/src/parts.c', '-o', made], check=True)
    kinds = re.findall(r'\bR_(?:AARCH64|X86_64)_(TLS\w+|GOTTPOFF|\w*TPOFF\w*)', output(tools / 'llvm-readelf', '-rW', made))
    assert kinds and all(k.startswith(('TLSDESC', 'TLSGD', 'TLSLD', 'DTPOFF')) for k in kinds), kinds
    return sorted(set(kinds))


def symbols(tools, path, *flags):
    listing = output(tools / 'llvm-nm', '-g', *flags, path)
    return {line.split()[-1].replace('@@', '@') for line in listing.splitlines() if len(line.split()) >= 2}


def check_shared(tools, triple, path, exports):
    dynamic = output(tools / 'llvm-readelf', '-dW', path)
    assert 'NODELETE' in dynamic and f'Library soname: [{path.name}]' in dynamic, dynamic
    needed = re.findall(r'Shared library: \[([^]]+)\]', dynamic)
    assert 'libc.so' in needed and set(needed) <= {'libc.so', 'libdl.so', 'libm.so', 'liblog.so'}, needed
    available = set()
    stubs = tools.parent / 'sysroot/usr/lib' / triple[:-2] / '29'
    for name in needed:
        available.update(symbols(tools, stubs / name, '-D', '--defined-only'))
    # Include weak imports too: -z defs accepts them even if the API has no such name.
    imports = symbols(tools, path, '-D', '--undefined-only')
    assert imports and not imports - available, imports - available
    loads = [line.split()[-1] for line in output(tools / 'llvm-readelf', '-lW', path).splitlines()
             if line.strip().startswith('LOAD ')]
    assert loads and min(int(a, 16) for a in loads) >= 16384, loads
    found = symbols(tools, path, '-D', '--defined-only')
    assert found == exports, found


def library(kova, tools, target, package, flags):
    triple = TARGETS[target]
    mode = 'release' if flags else 'dev'
    out = package / 'kova-out' / target / mode
    command = [kova, 'build', f'--target={target}', *flags]
    built = subprocess.run(command, cwd=package, text=True, stderr=subprocess.PIPE)
    # A development install need not contain the optional runtime. It must still explain how to add it.
    runtime = Path(os.getenv('KOVA_SELFHOST_RUNTIME_BIN', Path(kova).parent)) / 'kova-runtime' / triple
    if not runtime.exists():
        assert built.returncode == 1 and 'build_android.py' in built.stderr and triple in built.stderr, built
        assert not (out / 'libparts.a').exists()
        return
    assert built.returncode == 0, built.stderr
    exports = {'parts_pair', 'parts_terminal', 'parts_words', 'parts_services'}
    assert symbols(tools, out / 'libparts.a', '--defined-only') == exports
    check_shared(tools, triple, out / 'libparts.so', exports)
    header = (out / 'parts.h').read_text()
    link = next(line[3:] for line in header.splitlines() if line.startswith('// "$NDK_BIN/clang" '))
    assert f'--target={triple}' in link and link.endswith('"$KOVA_LIB/libparts.a" -llog -lm'), link
    app = package.parent / f'app {mode}'
    app.mkdir()
    source = '#include "parts.h"\nint app_call(int n) { return parts_pair(n); }\n'
    subprocess.run([*build_android.compiler(tools, triple), '-I', out, '-x', 'c', '-c', '-', '-o', 'app.o'],
                   cwd=app, input=source, text=True, check=True)
    subprocess.run(['sh', '-ec', link], cwd=app, check=True, env=dict(os.environ, NDK_BIN=str(tools), KOVA_LIB=str(out)))
    check_shared(tools, triple, app / 'libparts_jni.so', exports | {'app_call'})
    # A failing final link must not publish even the already finished archive.
    before = {p: p.stat().st_mtime_ns for p in out.glob('libparts.*')}
    manifest = package / 'kova.toml'
    original = manifest.read_text()
    manifest.write_text(original.replace('"log"', '"missing_parts"'))
    failed = subprocess.run(command, cwd=package, text=True, stderr=subprocess.PIPE)
    assert failed.returncode == 1 and 'error[c-lib]' in failed.stderr and triple in failed.stderr, failed
    assert before == {p: p.stat().st_mtime_ns for p in before} and (out / 'parts.h').read_text() == header
    manifest.write_text(original)
    print(f'{target} {mode}: library and archive consumer link, API 29, 16 KiB, NODELETE')


def main(kova, work):
    tools = build_android.toolchain()
    oldest_is_enforced(tools, work)
    for target in TARGETS:
        here = work / target
        here.mkdir()
        print(f'{target}: {macros_agree(kova, tools, target, here)} macros as Clang has them')
        package = shutil.copytree(HERE / 'package', here / 'library package')
        subprocess.run([kova, 'check', '--release', f'--target={target}'], cwd=package, check=True)
        refused = subprocess.run([kova, 'run', f'--target={target}'], cwd=package, text=True, stderr=subprocess.PIPE)
        assert refused.returncode == 2 and "can't start an app" in refused.stderr, refused
        for flags in ([], ['--release']):
            library(kova, tools, target, package, flags)
            made = []
            for name in ('first.o', 'again.o'):
                env = dict(os.environ, KOVA_INTERNAL_OBJECT=str(here / name))
                subprocess.run([kova, 'build', f'--target={target}', *flags], cwd=package, env=env, check=True)
                made.append((here / name).read_bytes())
            assert made[0] == made[1], 'two builds differ'
            count = read_object(tools, target, here / 'first.o', here)
            print(f'{target} {" ".join(flags) or "development"}: {count} instructions, position-independent')
        print(f'{target}: thread-local data of C by {", ".join(c_thread_locals(tools, target, here))}')


if __name__ == '__main__':
    main(os.path.abspath(sys.argv[1]), Path(sys.argv[2]).resolve())
