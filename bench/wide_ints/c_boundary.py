"""Check both sides of the C boundary: c_boundary.py KOVA [clang gcc] [--target browser-wasm]."""
import argparse
import os
from pathlib import Path
import shutil
import subprocess
import tempfile


CASE = Path(__file__).resolve().parents[2] / 'tests/cases/c-abi/c_wide_integers'


def package(root, name, body):
    path = root / name
    (path / 'src').mkdir(parents=True)
    (path / 'kova.toml').write_text(f'name = "{name}"\nversion = "0.1.0"\n')
    (path / 'src/main.kova').write_text(body)
    return path


def cross(root, library, kova, mode, target):
    # Run the same C host inside a target executable, without a target library loader.
    vendor = library / 'vendor'
    vendor.mkdir()
    shutil.copy(root / 'widen.h', vendor)
    host = (library / 'host.c').read_text().replace('int main(void)', 'int call_exports(void)')
    (vendor / 'host.c').write_text(host)
    with (library / 'c.h').open('a') as header:
        header.write('int call_exports(void);\n')
    manifest = library / 'kova.toml'
    manifest.write_text(manifest.read_text().replace('"words.c"', '"words.c", "vendor/host.c"'))
    (library / 'src/main.kova').write_text('''import c

#c(thread_bound)
fn main() u8 {
    return u8(c::call_exports())
}
''')
    subprocess.run([kova, 'build', *mode, f'--target={target}', f'--out-dir={root}', library], check=True)
    if target == 'browser-wasm':
        command = ['node', CASE.parents[3] / 'tools/wasm_run.mjs', root / 'app.c.js']
    else:
        command = ['qemu-aarch64-static', root / 'widen']
    subprocess.run(command, check=True)


def check(root, kova, cc, mode, target):
    def run(*args):
        subprocess.run(args, cwd=root, env=os.environ | {'CC': cc}, check=True)

    library = shutil.copytree(CASE, root / 'library', ignore=shutil.ignore_patterns('kova-out'))
    run(kova, 'build', *mode, f'--out-dir={root}', library)
    if target:
        cross(root, library, kova, mode, target)
        return
    other = package(root, 'other', 'export c fn other_identity(x: u256) u256 {\n    return x\n}\n')
    run(kova, 'build', *mode, f'--out-dir={root}', other)
    (root / 'both.c').write_text('''#include "widen.h"
#include "other.h"
#include "widen.h"
int main(void) {
    struct kova_u256 x = {{1, 2, 3, 4}};
    return widen_words(x).words[3] != 4;
}
''')
    for language, standard in [('c', 'c11'), ('c++', 'c++11')]:
        compiler = [cc, '-Wall', '-Werror', '-x', language, '-std=' + standard]
        run(*compiler, '-fsyntax-only', 'both.c')
        compiler.append('-U__SIZEOF_INT128__')
        run(*compiler, '-c', 'both.c', '-o', 'both.o')
        run(cc, 'both.o', 'libwiden.a', '-lm', '-o', 'both')
        run(root / 'both')
        for statement in ['widen_macro()', 'widen_pair(0)', 'sizeof(Entry)',
                          'widen_call(0, 0, x)', 'sizeof(kova_i128)']:
            code = '#include "widen.h"\nvoid bad(struct kova_u256 x) { (void)' + statement + '; }\n'
            result = subprocess.run([*compiler, '-fsyntax-only', '-'], cwd=root, input=code,
                                    text=True, capture_output=True)
            if not result.returncode or not any(t in result.stderr for t in ('incomplete', 'Entry', 'kova_')):
                raise SystemExit(f'{cc} {language}: expected incomplete type for {statement}: {result.stderr}')
    if shutil.which('clang-cl'):
        for language in ['/TC', '/TP']:
            run('clang-cl', '/nologo', '/Zs', language, '/U__SIZEOF_INT128__', '/clang:-ffreestanding', 'both.c')
    consumer = package(root, 'consumer', '''import c

#c(never_blocks)
fn main() {
    if c::next_value() != (1 << 192) {
        panic("wrong high word")
    }
}
''')
    (consumer / 'c.h').write_text((root / 'other.h').read_text() + '''
static inline struct kova_u256 next_value(void) {
    struct kova_u256 x = {{0, 0, 0, 1}};
    return x;
}
''')
    run(kova, 'run', *mode, consumer)
    run(cc, '-std=c11', '-Wall', '-Wextra', '-Werror', '-I.', library / 'host.c', 'libwiden.a', '-lm', '-o', 'host')
    run(root / 'host')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kova', type=Path)
    parser.add_argument('drivers', nargs='*')
    parser.add_argument('--target', choices=['browser-wasm', 'linux-arm64'])
    args = parser.parse_args()
    for compiler in args.drivers or ['cc']:
        for flags in [[], ['--release']]:
            with tempfile.TemporaryDirectory() as d:
                check(Path(d), args.kova.resolve(), compiler, flags, args.target)
