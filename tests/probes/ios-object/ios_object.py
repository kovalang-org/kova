"""Check the two C environments, their calling conventions and the objects Kova writes for them."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'tools'))
import c_abi_tables  # noqa: E402
import c_layout_tables as layouts  # noqa: E402

SLICES = [('device', 'iphoneos', 'arm64-apple-ios17.4', 'IOS'),
          ('simulator', 'iphonesimulator', 'arm64-apple-ios17.4-simulator', 'IOSSIMULATOR')]


def output(*args, **kwargs):
    return subprocess.run(args, check=True, stdout=subprocess.PIPE, text=True, **kwargs).stdout


def clang_header():
    """Ask each SDK's Clang, without changing its default processor. Check absence as well as values."""
    macros = []
    expected = (Path(c_abi_tables.TABLES) / 'apple_arm64.txt').read_text()
    table = (layouts.TABLES / 'ios_arm64.txt').read_text()
    for _, sdk, triple, _ in SLICES:
        clang = output('xcrun', '--sdk', sdk, '--find', 'clang').strip()
        assert c_abi_tables.table('apple_arm64', clang, triple=triple) == expected, triple
        for name, lines in layouts.generated('ios-arm64'):
            before = [] if name == 'shared' else layouts.SHARED
            rows = layouts.rows(clang, ['--target=' + triple], before, lines)
            assert rows == layouts.kept_rows(table, name, lines), (triple, name)
        listed = output('xcrun', '--sdk', sdk, 'clang', '-target', triple, '-std=gnu11', '-E', '-dM', '-x', 'c', os.devnull)
        macros.append(dict(re.findall(r'^#define (\w+) (.*)$', listed, re.M)))
    header = []
    for sim, values in enumerate(macros):
        header.append(f'#if TARGET_OS_SIMULATOR == {sim}')
        compared = 0
        for name in sorted(macros[0].keys() | macros[1].keys()):
            if name.endswith('_TYPE__'):
                header.append(f'_Static_assert(__builtin_types_compatible_p({name}, {values[name]}), "{name}");')
            elif name.startswith(('TARGET_', '__ARM', '__AARCH', '__APPLE', '__ENVIRONMENT_', '__SIZEOF_', '__arm', '__aarch')):
                if name in values:
                    header.append(f'#if !defined({name}) || {name} != {values[name]}')
                else:
                    header.append(f'#ifdef {name}')
                header += [f'#error {name} differs from Clang', '#endif']
            else:
                continue
            compared += 1
        assert compared > 100, compared
        header.append('#endif')
        print(f'{SLICES[sim][1]}: Apple arm64 ABI, layouts and {compared} macro checks')
    return '\n'.join(header) + '''
#include <TargetConditionals.h>
#include <CoreGraphics/CoreGraphics.h>
#import <QuartzCore/QuartzCore.h>
#if TARGET_OS_SIMULATOR
#include "src/sim.h"
#else
#define NUMBER 2
#endif
'''


def instructions(path):
    listing = output('xcrun', 'llvm-objdump', '-d', '--mattr=+v8a', path)
    # Each function can have strings and constants after its code in __text. Follow branches
    # from every function, not the bytes of a constant after a return.
    pending = [int(at, 16) for at in re.findall(r'^([0-9a-f]+) <', listing, re.M)]
    code, words = {}, {}
    for at, word, line in re.findall(r'^\s*([0-9a-f]+):\s+([0-9a-f]{8})\s+(.*)$', listing, re.M):
        code[int(at, 16)] = line
        words[int(at, 16)] = int(word, 16)
    if '<unknown>' not in listing:
        return list(code.values())
    seen = {}
    while pending:
        at = pending.pop()
        while at in code and at not in seen:
            line = seen[at] = code[at]
            op = line.split()[0]
            if op in ('b', 'bl', 'cbz', 'cbnz', 'tbz', 'tbnz') or op.startswith('b.'):
                pending.append(int(re.search(r'0x([0-9a-f]+) <', line)[1], 16))
            if op == 'br':
                # Release jump table: cmp, b.hi, adr, ldrsw, add, br. Offsets are relative
                # to the table, which follows the code.
                limit = int(re.match(r'cmp\s+\w+, #(0x\w+)', code[at - 20])[1], 16)
                table = int(re.match(r'adr\s+x16, (0x\w+)', code[at - 12])[1], 16)
                for i in range(limit + 1):
                    dest = (table + words[table + 4 * i]) & 0xffffffff
                    assert dest in code
                    pending.append(dest)
            if op in ('b', 'br', 'ret', 'brk', 'udf'):
                break
            at += 4
    assert seen
    return list(seen.values())


def platforms(work, numbers):
    for (label, sdk, _, platform), number in zip(SLICES, numbers):
        path = work / f'app.{label}.o'
        version = output('xcrun', 'vtool', '-show-build', path)
        fields = dict(re.findall(r'^\s*(platform|minos|sdk)\s+(\S+)', version, re.M))
        expected = output('xcrun', '--sdk', sdk, '--show-sdk-version').strip()
        assert fields == dict(platform=platform, minos='17.4', sdk=expected), version
        assert any(re.match(rf'mov\s+x0, #0x{number}\b', line) for line in instructions(path)), label
        print(label, fields, 'NUMBER', number)


def main(kova, work):
    env = dict(os.environ, KOVA_INTERNAL_OBJECT=str(work / 'app'))

    def run(command, *flags):
        subprocess.run([kova, command, '--target=ios-arm64', *flags], cwd=work, env=env, check=True)

    (work / 'src').mkdir()
    (work / 'kova.toml').write_text('name = "app"\nversion = "0.1.0"\ntargets = ["ios-arm64"]\n')
    (work / 'src/main.kova').write_text('import c\n\nfn main() u8 {\n    return u8(c::NUMBER)\n}\n')
    (work / 'c.h').write_text(clang_header())
    sim = work / 'src/sim.h'
    sim.write_text('#define NUMBER 7\n')
    run('check')
    run('build')
    platforms(work, (2, 7))
    device = (work / 'app.device.o').read_bytes()
    sim.write_text('#define NUMBER 9\n')
    run('build')
    platforms(work, (2, 9))
    assert device == (work / 'app.device.o').read_bytes()

    # The device must not write inferred types before the simulator sees the source.
    source = work / 'src/main.kova'
    original = source.read_text()
    untyped = original.replace('fn main()', 'fn number()') + '\nfn main() u8 {\n    let n = number()\n    return n\n}\n'
    source.write_text(untyped)
    bad = subprocess.run([kova, 'build', '--target=ios-arm64'], cwd=work, env=env, capture_output=True)
    assert bad.returncode == 1 and b'error[untyped-local]' in bad.stderr and source.read_text() == untyped, bad
    source.write_text(original)

    # A missing header with an installed SDK is an error, not a reason to skip a module.
    sim.write_text('#include <IOSNotReal.h>\n')
    bad = subprocess.run([kova, 'check', '--target=ios-arm64'], cwd=work, env=env, capture_output=True, text=True)
    assert bad.returncode == 1 and "error[c-header]: on the iOS simulator: 'IOSNotReal.h' not found" in bad.stdout, bad

    # Confirm that the disassembler really rejects LSE, dot product and FP16 arithmetic before trusting it.
    newer = work / 'newer.o'
    output('xcrun', '--sdk', 'iphoneos', 'clang', '-target', SLICES[0][2], '-march=armv8.2-a+dotprod+fp16',
           '-x', 'assembler', '-c', '-', '-o', newer,
           input='ldadd x0, x1, [x2]\nsdot v0.4s, v1.16b, v2.16b\nfadd v0.8h, v1.8h, v2.8h\n')
    assert instructions(newer) == ['<unknown>'] * 3
    for program in ('nbody', 'raytrace', 'json'):
        shutil.copytree(ROOT / 'bench' / program / 'kova', work / program, ignore=shutil.ignore_patterns('kova-out'))
        for flags in ([], ['--release']):
            run('build', program, *flags)
            for label, *_ in SLICES:
                code = instructions(work / f'app.{label}.o')
                assert len(code) > 500 and '<unknown>' not in code, (program, label, len(code))
                assert not any(re.search(r'\b[wx]18\b', line) for line in code), (program, label, 'reserved x18')
                print(program, *flags, label, len(code), 'Armv8.0 instructions')


if __name__ == '__main__':
    main(Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve())
