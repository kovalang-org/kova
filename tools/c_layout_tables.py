#!/usr/bin/env python3
"""Writes src/c_table/testdata/<target>.txt: how Clang lays out the records and enums of a set of headers for a target.
src/c_table/layouts.test.kova reads the same headers with the compiler's C reader and compares every row.

Run from anywhere: `python3 tools/c_layout_tables.py` writes the tables; `--check` only compares and exits 1 on a
difference. It needs `clang` on PATH, 18 or newer (23 for Windows `packed_records`, whose rows an older one keeps), or the
one `--clang` names, and no headers or SDK. Edit the generator below, never the tables.

A table is a list of headers. Each is a line `header NAME`, its C indented by two spaces, then what Clang says:

  struct pair 16 8: 0 64       size and alignment in bytes, then each field's offset in bits, in order,
                               those of unnamed bit-fields and anonymous members included
  enum color 4 unsigned        the size and sign of its integer
  RED 0                        an enumerator's value; its type differs between Clang's versions
"""

import argparse
from pathlib import Path
import random
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
TABLES = ROOT / 'src/c_table/testdata'
# MinGW's bit-fields are Microsoft's by GCC's default, which not every Clang has.
TARGETS = {
    'windows-x86_64': ['--target=x86_64-w64-mingw32', '-mms-bitfields'],
    'ios-arm64': ['--target=arm64-apple-ios17.4'],
    'android-arm64': ['--target=aarch64-linux-android29'],
    'android-x86_64': ['--target=x86_64-linux-android29'],
}

# Clang ignored `packed` on these bit-fields until 23, where it does as GCC: an older one leaves those rows as they are.
PACKED_SINCE = 23

# The integers a bit-field can have, with their widths.
INTEGERS = {
    '_Bool': 1, 'char': 8, 'signed char': 8, 'unsigned char': 8, 'short': 16, 'unsigned short': 16, 'int': 32,
    'unsigned': 32, 'long': 32, 'unsigned long': 32, 'long long': 64, 'unsigned long long': 64,
    '__INT64_TYPE__': 64, '__SIZE_TYPE__': 64, '__WCHAR_TYPE__': 16, 'enum small': 32, 'enum large': 64,
    '__int128': 128, 'unsigned __int128': 128,
}
OTHERS = ['float', 'double', 'long double', 'void *', 'int (*)(void)', '__builtin_va_list', '_Complex float',
          '_Complex double', 'float4', 'char8', 'loose', 'tight', 'struct bytes3', 'struct mixed', 'union either',
          'struct tightest', 'struct wide32']
SHARED = '''\
typedef float float4 __attribute__((vector_size(16)));
typedef char char8 __attribute__((vector_size(8)));
typedef int loose __attribute__((aligned(16)));
typedef int tight __attribute__((aligned(1)));
enum small { SMALL_LOW = -1, SMALL_HIGH = 1 };
enum large { LARGE_LOW = 1, LARGE_HIGH = 0x100000000 };
struct bytes3 { char a[3]; };
struct mixed { char a; double b; short c; };
union either { char a[5]; int b; };
struct __attribute__((packed)) tightest { char a; long long b; };
struct __attribute__((aligned(32))) wide32 { char a; };
'''.splitlines()
ENUMS = '''\
enum unsigned_int { UI_A, UI_B = 0xffffffff };
enum signed_int { SI_A = -0x7fffffff - 1, SI_B = 0x7fffffff };
enum just_wide { JW_A = -1, JW_B = 0xffffffff };
enum wide { W_A = 1, W_B = 0x7fffffffffffffff };
enum widest { WW_A, WW_B = 0xffffffffffffffff };
enum negative_wide { NW_A = -0x7fffffffffffffff - 1, NW_B = 5 };
enum __attribute__((packed)) packed_byte { PB_A = 255 };
enum __attribute__((packed)) packed_short { PS_A = -129 };
enum long_suffix { LS_A = 1L, LS_B = 2UL };
struct with_enums { char a; enum unsigned_int b; char c; enum wide d; enum packed_byte e; };
'''.splitlines()
PACKED_BITS = '''\
struct packed_bits { char a : 3; int b : 9 __attribute__((packed)); char c; };
struct packed_aligned { char a; int b; int c : 3; } __attribute__((packed, aligned(4)));
'''.splitlines()
# Every way a header asks for another alignment.
ASKED = '''\
struct declspec_align { char a; int b; } __declspec(align(16));
struct __declspec(align(8)) declspec_first { char a; };
struct __declspec(packed) declspec_packed { char a; int b; };
struct declspec_field { char a; __declspec(align(32)) short b; char c; };
struct alignas_field { char a; _Alignas(16) char b; char c; };
struct alignas_bits { char a : 3; __attribute__((aligned(4))) char b : 2; char c : 3; };
struct packed_field { char a; int b __attribute__((packed)); long long c; };
struct packed_zero { char a : 1; long long : 0; char b; } __attribute__((packed));
struct flexible { int n; double items[]; };
struct flexible_bits { char n : 3; short items[]; };
struct zero_length { char n; long long items[0]; };
struct only_zero_width { int : 0; };
struct unnamed_only { int : 5; };
struct zero_first { int : 0; char a; };
struct zero_after_char { char a; long long : 0; char b; };
struct zero_after_bits { char a : 1; long long : 0; char b; };
struct zeros { char a : 1; int : 0; long long : 0; char b; };
struct anonymous { char a; struct { int b : 3; char c; }; union { short d; long long : 7; }; char e; };
union zero_width { char a; int : 0; };
union only_zero { int : 0; };
union aligned_bits { char a; __attribute__((aligned(16))) int b : 3; };
#pragma pack(push, 1)
struct pack1 { char a; long long b; int c : 5; short d : 9; };
#pragma pack(push, 4)
struct pack4 { char a; long long b; _Alignas(16) char c; };
#pragma pack(pop)
struct pack1_again { char a; struct mixed b; loose c; };
#pragma pack(pop)
#pragma pack(2)
struct pack2 { char a; int b : 3; long long : 0; int c; };
#pragma pack()
struct unpacked { char a; int b; };
#pragma pack(1)
#pragma pack(0)
struct pack0 { char a; int b; };
#pragma pack(pop)
struct popped_too_often { char a; long long b; };
struct packed_midway {
#pragma pack(1)
char a; int b; };
#pragma pack()
#pragma ms_struct on
struct bits_and_ints { _BitInt(24) a; _BitInt(40) b; char c; _BitInt(24) d : 5; } __attribute__((ms_struct));
'''.splitlines()


def field(name, base, array=''):
    """A field of type `base`, which may be a function pointer's."""
    return f'{base.replace("(*)", f"(*{name}{array})")};' if '(*)' in base else f'{base} {name}{array};'


def generated(target):
    """Each header's name and lines."""
    yield 'shared', SHARED
    yield 'types', [f'struct type{i} {{ char a; {field("b", t)} char c; }};' for i, t in enumerate([*INTEGERS, *OTHERS])]
    # Each type at every width, on its own and with a `char` between.
    lines = []
    for i, (base, bits) in enumerate(INTEGERS.items()):
        run = ' '.join(f'{base} b{w} : {w};' for w in range(1, bits + 1))
        lines.append(f'struct widths{i} {{ char a; {run} char z; }};')
        lines += [f'struct alone{i}_{w} {{ char a; {base} b : {w}; char z; }};' for w in sorted({1, bits // 2 or 1, bits})]
        lines.append(f'union widths_of{i} {{ {base} a : {bits}; {base} : 1; }};')
    yield 'widths', lines
    yield 'enums', ENUMS
    # `__declspec` and `ms_struct` ask for Microsoft's rules, which only headers for Windows do.
    microsoft = target.startswith('windows')
    yield 'asked', [line for line in ASKED if microsoft or not re.search('__declspec|ms_struct', line)]
    pick = random.Random(20)
    for kind, count in (('mixed', 220), ('packed', 90), ('nested', 60)):
        yield kind + '_records', [*(PACKED_BITS if kind == 'packed' else []), *mixed(pick, kind, count)]


def mixed(pick, kind, count):
    for i in range(count):
        union, fields = pick.random() < 0.2, []
        pack = pick.choice([1, 2, 4, 8, 16]) if kind == 'packed' and pick.random() < 0.5 else 0
        for k in range(pick.randint(1, 7)):
            if pick.random() < 0.65:
                # Two sizes at most, so that units are shared.
                base = pick.choice(pick.choice([['char', 'unsigned char', '_Bool'], ['int', 'unsigned', 'long', 'enum small'],
                                                list(INTEGERS)]))
                width = pick.choice([0, pick.randint(1, INTEGERS[base]), pick.randint(1, min(INTEGERS[base], 9))])
                name = '' if width == 0 or pick.random() < 0.2 else f'f{k}'
                asked = f' __attribute__((aligned({pick.choice([1, 2, 8])})))' if name and pick.random() < 0.08 else ''
                asked += ' __attribute__((packed))' if name and kind == 'packed' and pick.random() < 0.15 else ''
                fields.append(f'{base} {name}: {width}{asked};')
            else:
                known = [*(t for t in INTEGERS if '128' not in t), *OTHERS]
                base = f'struct nested{pick.randrange(i)}' if kind == 'nested' and i else pick.choice(known)
                array = f'[{pick.randint(1, 3)}]' if pick.random() < 0.2 and base != 'loose' else ''
                fields.append(field(f'f{k}', base, array))
        if union and not any(' f' in f for f in fields):
            fields.append('char last;')
        asked = ''
        if kind == 'packed' and not pack:
            asked = pick.choice([' __attribute__((packed))', ' __attribute__((packed, aligned(2)))', ' __attribute__((aligned(16)))'])
        record = f'{"union" if union and kind != "nested" else "struct"} {kind}{i} {{ {" ".join(fields)} }}{asked};'
        yield from [f'#pragma pack(push, {pack})', record, '#pragma pack(pop)'] if pack else [record]


def clang(command, flags, text, *more):
    with tempfile.TemporaryDirectory(prefix='c-layout-tables.') as scratch:
        (Path(scratch) / 'c.h').write_text(text)
        return subprocess.run([command, '--no-default-config', *flags, '-std=gnu11', '-w', '-x', 'c', *more, 'c.h'],
                              cwd=scratch, check=True, stdout=subprocess.PIPE, text=True).stdout


def rows(command, flags, before, lines):
    """What Clang says of the records and enums in `lines`, after the headers in `before`."""
    text = '\n'.join(lines) + '\n'
    whole = '\n'.join(before) + '\n' + text
    # Clang shows a record's layout where one is first asked for. `-fdump-record-layouts-complete` asks at the `}`, before
    # an attribute after it is read.
    records = [f'{kind} {name}' for kind, name in dict.fromkeys(
        re.findall(r'\b(struct|union) (?:__\w+\(.*?\)+ )*(\w+) \{', text))]
    sizes = ', '.join(f'sizeof({name})' for name in records) or '0'
    dump = clang(command, flags, f'{whole}const unsigned long long kova_sizes[] = {{ {sizes} }};\n', '-fsyntax-only',
                 '-Xclang', '-fdump-record-layouts-simple')
    layouts = {}
    for name, size, alignment, offsets in re.findall(
            r'^Type: (.*)\n(?:.*\n)*?  Size:(\d+)\n(?:.*\n)*?  Alignment:(\d+)\n(?:.*\n)*?  FieldOffsets: \[(.*?)\]>', dump, re.M):
        layouts[name] = f'{name} {int(size) // 8} {int(alignment) // 8}: {offsets.replace(",", "")}'.rstrip()
    out = [layouts[name] for name in records]
    enums, enumerators = [], []
    for tag, body in re.findall(r'\benum (?:__\w+\(.*?\)+ )?(\w+) \{(.*?)\}', text):
        enums.append(f'enum {tag}')
        enumerators += re.findall(r'(?:^|,)\s*(\w+)', body)
    if enums:
        numbers = [n for e in enums for n in (f'sizeof({e})', f'({e})-1 < ({e})1')]
        numbers += [n for e in enumerators for n in (f'(unsigned long long)({e})', f'{e} < 0')]
        asm = clang(command, flags, f'{whole}const unsigned long long kova_rows[] = {{ {", ".join(numbers)} }};\n', '-S',
                    '-o', '-')
        # A run of zeros is one `.zero`.
        got = []
        for directive, number in re.findall(r'\.(quad|xword|zero)\s+(-?\d+)', asm[asm.index('kova_rows:'):]):
            got += [int(number) % (1 << 64)] if directive != 'zero' else [0] * (int(number) // 8)
        pairs = zip(enums + enumerators, got[::2], got[1::2])
        out += [f'{name} {number} {"signed" if below else "unsigned"}' if ' ' in name else
                f'{name} {number - (1 << 64) if below else number}' for name, number, below in pairs]
    return out


def kept_rows(table, name, lines):
    """The rows `table` has for a header of these lines."""
    for block in table.split('\nheader ')[1:]:
        title, *kept = block.rstrip('\n').splitlines()
        if title == name and kept[:len(lines)] == ['  ' + line for line in lines]:
            return kept[len(lines):]
    sys.exit(f'{name}: its rows need Clang {PACKED_SINCE}')


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--check', action='store_true', help='compare only; exit 1 on a difference')
    parser.add_argument('--clang', default='clang', help='the Clang to ask (default: the one on PATH)')
    args = parser.parse_args()
    version = re.search(r'^(?:\w+ )?clang version (\d+)', subprocess.check_output([args.clang, '--version'], text=True), re.M)
    stale = []
    for target, flags in TARGETS.items():
        path = TABLES / f'{target.replace("-", "_")}.txt'
        old = path.read_text() if path.exists() else ''
        text = (f'# How Clang lays out these headers for {target}. Written by c_layout_tables.py, which\n'
                '# documents the format; never edit by hand.\n')
        for name, lines in generated(target):
            # The generated headers use the first one's types.
            before = [] if name == 'shared' else SHARED
            if name == 'packed_records' and target.startswith('windows') and (not version or int(version[1]) < PACKED_SINCE):
                made = kept_rows(old, name, lines)
            else:
                made = rows(args.clang, flags, before, lines)
            text += '\n'.join([f'\nheader {name}', *('  ' + line for line in lines), *made]) + '\n'
        if text == old:
            continue
        if args.check:
            stale.append(str(path.relative_to(ROOT)))
        else:
            path.parent.mkdir(exist_ok=True)
            path.write_text(text)
            print(f'wrote {path.relative_to(ROOT)}')
    if stale:
        sys.exit('stale: ' + ', '.join(stale))


if __name__ == '__main__':
    main()
