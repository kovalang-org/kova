#!/usr/bin/env python3
"""Writes the C ABI placement tables, src/abi/testdata/<convention>.txt: where Clang
passes every scalar leaf of the arguments and the result of each case in CASES, under x86-64 SysV
(`sysv`), AAPCS64 on Linux (`aapcs64`), Apple arm64 (`apple_arm64`), Android (`android_arm64`, `android_x86_64`) and
Windows (`win64`, `win_arm64`).
src/abi/placement.test.kova checks the compiler's placement functions against every line. It
also reads sysv_corpus.txt there, a fixed record this script doesn't write.

Run from anywhere: `python3 tools/c_abi_tables.py` writes the tables; `--check` only compares and
exits 1 on a difference. It needs `clang` on PATH with the X86 and AArch64 targets, or the one
`--clang` names, but no headers or SDK: the generated C includes nothing. Clang 18, 19, 21, 22 and 23
give the same bytes. Another version may pick an instruction the interpreter doesn't follow, which
stops the script and never changes a table. Edit CASES or the interpreter below, never the tables.

How it reads Clang. For each target, one C file holds every case as a function compiled with
`clang --target=<triple> -O1 -S` (no vectorizer, no sibling calls, no frame pointer):
- a fixed prototype is a callee that copies each argument to a global of its type and returns a
  global: `R f(A0 a0, A1 a1) { g0 = a0; g1 = a1; return gr; }`;
- a sub-word integer result is `T f(int x) { return x; }`, whose register shows whether the callee
  widens it;
- a variadic prototype is a caller that passes globals: `void c(void) { v(g0, g1, g2); }`.
A small interpreter runs the function's straight-line assembly and follows each byte: from where
it arrives (an argument register, the incoming stack, memory behind an incoming pointer) to the
global it is stored in, or from the globals to the registers and stack the call reads. An
arithmetic instruction it doesn't follow (X86_DEST_ONLY, ARM_DEST_ONLY) makes its destination
register unknown; a leaf that reaches an unknown byte, a branch, an address with an index, or any
other instruction stops the script with the case and the line.

Table format, one block per case, a blank line between:
  case NAME
  sig A0, A1 -> R        each value: a scalar `i4` (kind i/u/f/v: signed, unsigned, float,
                         vector, b: the bytes a bit-field's bits occupy, n: an unnamed
                         one's, which no `arg` or `ret` line lists; size in bytes) or a record `{f4@0 i4@4}:8:4` (leaves at their
                         offsets, then size and alignment, and `/N` where the alignment before
                         the record's own attribute, its members' greatest, differs); `void`
                         result; `A0, ... A1` puts the
                         variadic extras after `...`
  arg 0=rdi+0 4=xmm0+0   per argument, per leaf: leaf offset = register+byte or stack+offset (from
                         the stack pointer at the call); a leaf split across registers is its
                         pieces `x1+1:7,x2+0:1` (place:length); alternatives joined by `|` (a Win64
                         variadic float travels twice); `!s`/`!z` where the register holds the
                         sub-word integer widened to 32 bits; `ref LOC` where the address of a
                         copy travels at LOC
  ret …                  `none`, the result's leaves as for an argument, or `ref REG` (hidden
                         address) with `echo REG` where the callee returns that address
  stack N                outgoing stack bytes: the end of the last stack leaf (or address) rounded
                         up to 8, at least Win64's 32 home bytes
  al N                   x86-64 SysV variadic calls: the vector register count in `al`
Only leaf bytes are compared: a padding byte in a register is unspecified, and the stack size
assumes no stack record ends in more than seven bytes of padding."""

import argparse
import os
import re
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TABLES = os.path.join(ROOT, 'src', 'abi', 'testdata')

TARGETS = {
    'sysv': 'x86_64-linux-gnu',
    'aapcs64': 'aarch64-linux-gnu',
    'apple_arm64': 'arm64-apple-macos15',
    'android_arm64': 'aarch64-linux-android29',
    'android_x86_64': 'x86_64-linux-android29',
    'win_arm64': 'aarch64-windows-gnu',
    'win64': 'x86_64-windows-gnu',
}
ANDROID = ('android_arm64', 'android_x86_64')
ARM = ('aapcs64', 'apple_arm64', 'android_arm64', 'win_arm64')
QUAD = {'aapcs64', *ANDROID}

# Scalars: C spelling, size, alignment, leaf kind.
SCALARS = {
    'i8': ('signed char', 1, 'i'), 'u8': ('unsigned char', 1, 'u'),
    'i16': ('short', 2, 'i'), 'u16': ('unsigned short', 2, 'u'),
    'i32': ('int', 4, 'i'), 'u32': ('unsigned', 4, 'u'),
    'i64': ('long long', 8, 'i'), 'u64': ('unsigned long long', 8, 'u'),
    'ptr': ('void *', 8, 'u'),
    'f32': ('float', 4, 'f'), 'f64': ('double', 8, 'f'),
    'f80': ('long double', 16, 'f'),  # x86-64 only: x87, sixteen bytes; on Win64 only in records
    'f128': ('long double', 16, 'f'),  # AAPCS64 (Linux) and Android: IEEE quad precision
    'f64l': ('long double', 8, 'f'),  # Apple and Windows arm64: `double`
    'v2f32': ('vf2', 8, 'v'), 'v4f32': ('vf4', 16, 'v'), 'v2f64': ('vd2', 16, 'v'),
}
VECTOR_TYPEDEFS = ('typedef float vf2 __attribute__((vector_size(8)));\n'
                   'typedef float vf4 __attribute__((vector_size(16)));\n'
                   'typedef double vd2 __attribute__((vector_size(16)));\n')


class S:
    """A struct: members in order; `align` its alignment attribute, `packed` C's."""

    def __init__(self, *members, align=None, packed=False):
        self.members, self.align, self.packed = members, align, packed


class U:
    """A union."""

    def __init__(self, *members):
        self.members = members


class A:
    """An array of `n` items, as a member."""

    def __init__(self, n, item):
        self.n, self.item = n, item


class Bf:
    """An `unsigned` bit-field of `width` bits, named unless `named` is false."""

    def __init__(self, width, named=True):
        self.width, self.named = width, named


class Al:
    """A member with `_Alignas(n)`."""

    def __init__(self, n, member):
        self.n, self.member = n, member


def layout(t):
    """(size, alignment, leaves) as C lays the type out: leaves (offset, kind, size)."""
    if isinstance(t, Al):
        size, align, leaves = layout(t.member)
        return size, max(align, t.n), leaves
    if isinstance(t, str):
        _, size, kind = SCALARS[t]
        return size, size, [(0, kind, size)]
    if isinstance(t, A):
        size, align, leaves = layout(t.item)
        return size * t.n, align, [(i * size + o, k, s) for i in range(t.n) for o, k, s in leaves]
    bit, align, leaves = 0, 1, []  # the next free bit
    for m in t.members:
        if isinstance(m, Bf) and m.width == 0:
            # A union's zero-width one: a leaf of no bytes (GCC's member). A struct's is no leaf,
            # and only aligns, which no case needs.
            if not isinstance(t, U):
                raise ValueError('a zero-width bit-field outside a union')
            leaves.append((0, 'n', 0))
            continue
        if isinstance(m, Bf):
            # In 32-bit units: a bit-field never crosses one. An unnamed one doesn't align its record
            # on x86-64 or Apple's arm64; on AAPCS64's Linux it does, as its `unsigned`, so a case's
            # record takes its alignment from another member (the generated C asserts the layout).
            at = 0 if isinstance(t, U) else bit
            if at // 32 != (at + m.width - 1) // 32:
                at = -(-at // 32) * 32
            leaves.append((at // 8, 'b' if m.named else 'n', (at + m.width - 1) // 8 - at // 8 + 1))
            bit = max(bit, at + m.width)
            if m.named:
                align = max(align, 4)
            continue
        size, malign, mleaves = layout(m)
        if getattr(t, 'packed', False):
            malign = 1
        at = -(-bit // 8)
        start = 0 if isinstance(t, U) else -(-at // malign) * malign
        leaves += [(start + o, k, s) for o, k, s in mleaves]
        bit = max(bit, 8 * (start + size))
        align = max(align, malign)
    at = -(-bit // 8)
    if getattr(t, 'align', None):
        align = max(align, t.align)
    return -(-at // align) * align, align, leaves


def natural(t):
    """A record's alignment before its own attribute: its members' greatest (AAPCS64's natural
    alignment, Clang's unadjusted one)."""
    if isinstance(t, (str, A, Al)):
        return layout(t)[1]
    return 1 if getattr(t, 'packed', False) else \
        max((4 if m.named else 1) if isinstance(m, Bf) else layout(m)[1] for m in t.members)


def member_offsets(t):
    if isinstance(t, U):
        return [0] * len(t.members)
    out, at = [], 0
    for m in t.members:
        if isinstance(m, Bf):
            raise ValueError('a bit-field has no offset')
        size, malign, _ = layout(m)
        if t.packed:
            malign = 1
        at = -(-at // malign) * malign
        out.append(at)
        at += size
    return out


def c_type(t, name=''):
    """A C declaration of `name` with type `t`."""
    if isinstance(t, str):
        return f'{SCALARS[t][0]} {name}'.rstrip()
    if isinstance(t, Al):
        return f'_Alignas({t.n}) ' + c_type(t.member, name)
    if isinstance(t, Bf):
        return f'unsigned {name if t.named else ""} : {t.width}'
    if isinstance(t, A):
        return c_type(t.item, f'{name}[{t.n}]')
    word = 'union' if isinstance(t, U) else 'struct'
    attrs = []
    if getattr(t, 'packed', False):
        attrs.append('packed')
    if getattr(t, 'align', None):
        attrs.append(f'aligned({t.align})')
    attr = f' __attribute__(({", ".join(attrs)}))' if attrs else ''
    body = ' '.join(c_type(m, f'm{i}') + ';' for i, m in enumerate(t.members))
    return f'{word}{attr} {{ {body} }} {name}'.rstrip()


def spell(t):
    """The table's spelling of a value."""
    size, align, leaves = layout(t)
    if isinstance(t, str):
        return f'{SCALARS[t][2]}{SCALARS[t][1]}'
    nat = natural(t)
    return '{' + ' '.join(f'{k}{s}@{o}' for o, k, s in leaves) + f'}}:{size}:{align}' + \
        (f'/{nat}' if nat != align else '')


class Case:
    def __init__(self, name, args, ret=None, named=None, only=None):
        self.name, self.args, self.ret, self.named, self.only = name, args, ret, named, only

    def sig(self):
        args = [spell(a) for a in self.args]
        if self.named is not None:
            args = args[:self.named] + ['... ' + args[self.named]] + args[self.named + 1:] \
                if self.named < len(args) else args + ['...']
        return ' '.join([', '.join(args), '->', spell(self.ret) if self.ret else 'void']).lstrip()


IF = S('i32', 'f32')
FF = S('f32', 'f32')
FFF = S('f32', 'f32', 'f32')
FFFF = S('f32', 'f32', 'f32', 'f32')
DD = S('f64', 'f64')
DDD = S('f64', 'f64', 'f64')
DDDD = S('f64', 'f64', 'f64', 'f64')
LL = S('i64', 'i64')
LLL = S('i64', 'i64', 'i64')
CCC = S('i8', 'i8', 'i8')
DL = S('f64', 'i64')
LD = S('i64', 'f64')
DF = S('f64', 'f32')
CASES = [
    # Scalars, both banks, and what is left when one runs out.
    Case('scalars', ['i32', 'f64', 'ptr', 'f32', 'u64'], 'i64'),
    Case('ints_spill', ['i64'] * 10, 'i32'),
    Case('floats_spill', ['f64'] * 10, 'f64'),
    Case('mixed_spill', ['f32', 'i32'] * 9, 'f32'),
    Case('subword', ['i8', 'u8', 'i16', 'u16']),
    Case('subword_stack', ['i64'] * 8 + ['i8', 'i16', 'u8', 'i32', 'f32', 'i8']),
    Case('ret_i8', [], 'i8'),
    Case('ret_u16', [], 'u16'),
    Case('ret_f32', [], 'f32'),
    Case('ret_ptr', ['ptr'], 'ptr'),
    # Small records: one class per eightbyte, unions merged.
    Case('rec_i4f4', [IF, IF], IF),
    Case('rec_f2', [FF], FF),
    Case('rec_f3', [FFF], FFF),
    Case('rec_c3', [CCC, CCC], CCC),
    Case('rec_dl', [DL, LD], DL),
    Case('rec_ld', [], LD),
    Case('rec_df', [DF], DF),
    Case('rec_d1', [S('f64'), S('f32')], S('f64')),
    Case('rec_l2', [LL], LL),
    Case('rec_union', [U('i32', 'f32'), U('f32', A(2, 'f32'))], U('f64', 'i64')),
    Case('rec_nested', [S(S('f32', 'f32'), 'f64')], S(S('i16', 'i16'), 'f32')),
    Case('rec_array', [S(A(2, 'f64'))], S(A(4, 'i8'))),
    # Larger records: MEMORY on SysV, HFAs or by reference on arm64, by reference on Win64.
    Case('rec_l3', [LLL, 'i32'], LLL),
    Case('rec_f4', [FFFF], FFFF),
    Case('rec_d3', [DDD], DDD),
    Case('rec_d4', [DDDD, 'f64'], DDDD),
    Case('rec_d4_spill', ['f64'] * 6 + [DDDD, 'f64', DD]),
    Case('rec_f4_spill', ['f64'] * 5 + [FFFF, FFF, 'f32']),
    Case('rec_l2_spill', ['i64'] * 5 + [LL, 'i32', LL]),
    Case('rec_l3_spill', ['i64'] * 7 + [LLL, LLL, 'i32']),
    Case('rec_d2_spill', ['f64'] * 7 + [DD, 'f64']),
    Case('rec_mixed_spill', ['i64'] * 5 + [DL, 'i64', 'f64']),
    Case('rec_packed', [S('i8', 'i32', packed=True), S('i8', 'f64', packed=True)]),
    Case('rec_aligned16', ['i32', S('i64', 'i64', align=16), 'i32']),
    Case('rec_member_aligned16', ['i32', S(Al(16, 'i64'), 'i64'), 'i32', S(Al(16, 'i32'))]),
    Case('rec_aligned16_stack', ['i64'] * 8 + ['i32', S(Al(16, 'i64'), 'i64'), 'i32', S('i64', 'i64', align=16),
                                               'i32', DD, 'i32', S(Al(16, 'f64'), 'f64')]),
    # HFAs on the stack after a float, 16-aligned by a member and by the record's attribute, and a
    # packed one: Apple's Clang aligns each as its member, AAPCS64 to 16 where its natural
    # alignment is, else to 8.
    Case('rec_hfa_aligned16_stack', ['f64'] * 8 + ['f32', S(Al(16, 'f64'), 'f64'), 'f32',
                                                   S('f32', 'f32', 'f32', 'f32', align=16), 'f32',
                                                   S('f32', 'f32', packed=True)]),
    Case('rec_aligned32', ['i64'] * 6 + ['i32', S('i64', 'i64', 'i64', 'i64', align=32)]),
    Case('rec_small_stack', ['i64', 'f64'] * 8 + ['i8', S('i32', 'i32', 'i32'), 'i8', S('i8', 'i8'), 'i16', S('i16'),
                                           'f32', FFF, 'f32', S(A(2, 'v4f32'))]),
    # Bit-fields share a unit with other members as the System V layouts do (Microsoft's doesn't).
    Case('rec_bitfields', [S('i8', Bf(12), Bf(4)), S(Bf(7), Bf(3), 'i8', 'i16', Bf(30), Bf(20), 'f32')],
         S(Bf(20), Bf(20)), only={'sysv', 'aapcs64', 'apple_arm64', *ANDROID}),
    Case('rec_bitfields_alone', [S(Bf(12), Bf(4)), S(Bf(20), Bf(20), Bf(9))], S(Bf(3), Bf(9))),
    Case('rec_odd_sizes', [S('i8', 'i8'), S('i16', 'i8'), S('i32', 'i16'), S('i32', 'i32', 'i8')]),
    # An eightbyte of bit-fields alone, and one a bit-field shares with a float.
    Case('rec_bitfields_classes', [S(Bf(30), Bf(20), 'f32'), S('f32', Bf(8))], S('f32', Bf(8)),
         only={'sysv', 'aapcs64', 'apple_arm64', *ANDROID}),
    # Unnamed bit-fields. Where another integer shares their eightbyte or the record is MEMORY,
    # GCC and Clang agree on x86-64; elsewhere GCC counts them INTEGER and Clang ignores them,
    # and Kova refuses the record there. On arm64 both count them as members: no HFA.
    Case('rec_unnamed_agreed', [S('u64', Bf(5, False), 'i32'), S('u64', 'u64', Bf(5, False), 'f32')],
         S('f32', Bf(3, False), 'i16'), only={'sysv', 'aapcs64', 'apple_arm64', *ANDROID}),
    Case('rec_unnamed_no_hfa', [U('f32', Bf(5, False)), S('u64', Bf(5, False), 'f32'),
                                U(S('f32', 'f32'), Bf(5, False))], U('f64', Bf(7, False)),
         only={'aapcs64', 'apple_arm64', 'android_arm64'}),
    # A union's zero-width bit-field: an integer member to GCC on both targets, nothing to Clang.
    # They agree where another integer shares its eightbyte (x86-64) or the record is no HFA
    # anyway (arm64), or the record is MEMORY; elsewhere Kova refuses it but on Apple's arm64,
    # whose C is Clang's alone.
    Case('rec_zero_width_agreed', [U('i32', 'f32', Bf(0, False)), U(S('i32', 'i32', 'f32', 'f32'), Bf(0, False)),
                                   S(U('f32', Bf(0, False)), 'i32'), U(A(5, 'f32'), Bf(0, False))],
         U(S('i32', 'i32', 'f32', 'f32'), Bf(0, False)), only={'sysv', 'aapcs64', 'apple_arm64', *ANDROID}),
    Case('rec_zero_width_clang', [U('f32', Bf(0, False)), U(A(4, 'f64'), Bf(0, False)),
                                  S(U(Bf(0, False), 'f32'), 'f32')], U(A(2, 'f64'), Bf(0, False)),
         only={'apple_arm64'}),
    # Two floats padded to sixteen bytes: no HFA, and no even GPR pair by its attribute alone.
    Case('rec_aligned_floats', ['i32', S('f32', 'f32', align=16)], S('f32', 'f32', align=16)),
    # Vectors and vector aggregates.
    Case('vectors', ['v4f32', 'v2f32', 'v2f64'], 'v4f32'),
    Case('rec_vec', [S('v4f32')], S('v2f64')),
    Case('hva', [S('v4f32', 'v4f32'), S('v2f32', 'v2f32', 'v2f32')], S('v4f32', 'v4f32', 'v4f32', 'v4f32')),
    # Hidden result address beside register arguments.
    Case('memory_ret_args', ['i64', 'f64', 'i64', 'i64', 'i64', 'i64', 'i64'], LLL),
    Case('memory_ret_win_slots', ['f64', 'i64', 'f64', 'i64'], S('i32', 'i32', 'i32')),
    # x87.
    Case('x87_arg', ['f80', 'i32'], 'f80', only={'sysv'}),
    Case('x87_rec', [S('f80')], S('f80'), only={'sysv', 'win64'}),
    Case('x87_union', [U('f80', 'i32'), U('f80', 'f64')], U('f80', 'i32'), only={'sysv', 'win64'}),
    # Quad precision: an HFA member in one q register.
    Case('quad_arg', ['f128', 'i32'], 'f128', only=QUAD),
    Case('quad_rec', [S('f128')], S('f128'), only=QUAD),
    Case('quad_hfa', [S('f128', 'f128'), S('f128', 'f128', 'f128', 'f128')], S('f128', 'f128', 'f128'), only=QUAD),
    Case('quad_union', [U('f128', 'i64'), 'i32', U('f128', 'i64')], only=QUAD),
    Case('quad_mixed', [S('i32', 'f128')], S('i32', 'f128'), only=QUAD),
    Case('quad_stack', ['f128'] * 7 + [S('f128', 'f128'), S('f128')], only=QUAD),
    # Apple's `long double` is `double`: an HFA member in a d register, beside doubles too.
    Case('apple_ld_arg', ['f64l', 'i32'], 'f64l', only={'apple_arm64'}),
    Case('apple_ld_hfa', [S('f64l'), S('f64l', 'f64', A(2, 'f64l'))], S('f64', 'f64l'), only={'apple_arm64'}),
    Case('apple_ld_mixed', [S('f32', 'f64l')], S('f32', 'f64l'), only={'apple_arm64'}),
    # Variadic calls: the extras already promoted.
    # At x7 Clang puts the whole named record on the stack, even before an ellipsis.
    Case('win_pair_last', ['i32'] * 7 + [LL, 'i32'], only={'win_arm64'}),
    Case('win_named_pair_last', ['i32'] * 7 + [LL, 'f64'], named=8, only={'win_arm64'}),
    Case('win_ld_hfa', ['f64l', S('f64l', 'f64', A(2, 'f64l'))], S('f64', 'f64l'), only={'win_arm64'}),
    Case('win_named_hfa', ['f32', DD, S('f64', 'f64', 'f64'), 'f64'], named=3, only={'win_arm64'}),
    Case('var_quads', ['i32', 'f128', 'f64', S('f128'), 'f128'], named=1, only=QUAD),
    Case('var_ints', ['i32', 'i64', 'i32', 'ptr'], named=1),
    Case('var_floats', ['i32', 'f64', 'f64', 'f64'], named=1),
    Case('var_named_float', ['f64', 'f64', 'i32'], named=1),
    Case('var_many', ['ptr'] + ['i64'] * 7 + ['f64'] * 3, named=1),
    Case('var_records', ['i32', IF, LL, DD, LLL], named=1),
    Case('var_float_slots', ['i32', 'i32', 'f64', 'i32', 'f64', 'f64'], named=2),
    Case('var_aligned16', ['i32', 'v4f32', S('i64', 'i64', align=16), S(Al(16, 'i64'), 'i64'), 'i32'], named=1),
]


# ---- C generation

def emit_c(conv, cases):
    out = [VECTOR_TYPEDEFS, '#define H __attribute__((visibility("hidden")))\n']
    for c in cases:
        n = c.name
        types = list(c.args) + ([c.ret] if c.ret else [])
        for i, t in enumerate(types):
            tn = f'T_{n}_{i}'
            out.append(f'typedef {c_type(t, tn)};\n')
            size, align, _ = layout(t)
            out.append(f'_Static_assert(sizeof({tn}) == {size} && _Alignof({tn}) == {align}, "{tn}");\n')
            if not isinstance(t, (str, A)) and not any(isinstance(m, Bf) for m in t.members):
                for k, off in enumerate(member_offsets(t)):
                    out.append(f'_Static_assert(__builtin_offsetof({tn}, m{k}) == {off}, "{tn}.m{k}");\n')
        params = ', '.join(f'T_{n}_{i} a{i}' for i in range(len(c.args)))
        if c.named is not None:
            fixed = ', '.join(f'T_{n}_{i} a{i}' for i in range(c.named))
            out.append(f'void v_{n}({fixed}, ...);\n')
            for i in range(len(c.args)):
                out.append(f'extern H T_{n}_{i} g_{n}_{i};\n')
            call = ', '.join(f'g_{n}_{i}' for i in range(len(c.args)))
            out.append(f'void f_{n}(void) {{ v_{n}({call}); }}\n')
            continue
        if c.ret and subword(c.ret):
            assert not c.args
            out.append(f'T_{n}_0 f_{n}(int x) {{ return x; }}\n')
            continue
        body = ''
        for i, t in enumerate(c.args):
            gtype = 'int' if subword(t) else f'T_{n}_{i}'
            out.append(f'extern H {gtype} g_{n}_{i};\n')
            body += f' g_{n}_{i} = a{i};'
        rtype = 'void'
        if c.ret:
            rtype = f'T_{n}_{len(c.args)}'
            out.append(f'extern H {rtype} g_{n}_r;\n')
            body += f' return g_{n}_r;'
            # The caller shows where a result in registers arrives.
            call = ', '.join(f'g_{n}_{i}' for i in range(len(c.args)))
            out.append(f'{rtype} e_{n}({params or "void"});\n')
            out.append(f'void c_{n}(void) {{ g_{n}_r = e_{n}({call}); }}\n')
        out.append(f'{rtype} f_{n}({params or "void"}) {{{body} }}\n')
    return ''.join(out)


def subword(t):
    return isinstance(t, str) and SCALARS[t][2] in 'iu' and SCALARS[t][1] < 4


def compile_asm(conv, source, scratch, clang, triple):
    path = os.path.join(scratch, f'{conv}.c')
    with open(path, 'w') as f:
        f.write(source)
    flags = ['-O1', '-g0', '-fno-slp-vectorize', '-fno-vectorize', '-fno-optimize-sibling-calls',
             '-fomit-frame-pointer', '-fno-asynchronous-unwind-tables', '-fno-unwind-tables']
    if conv not in ARM:
        flags.append('-masm=intel')
    asm = os.path.join(scratch, f'{conv}.s')
    try:
        r = subprocess.run([clang, '--no-default-config', f'--target={triple}', *flags, '-S', path, '-o', asm],
                           capture_output=True, text=True)
    except FileNotFoundError:
        sys.exit(f'no {clang}: install Clang, or name one with --clang')
    if r.returncode != 0:
        sys.exit(f'{clang} for {conv} failed:\n{r.stderr}')
    with open(asm) as f:
        return f.read()


def functions(asm, arm):
    """Function name → instruction lines."""
    out, cur = {}, None
    for line in asm.splitlines():
        m = re.match(r'^_?([fc]_\w+):', line)
        if m:
            cur = out.setdefault(m.group(1), [])
            continue
        if not line.startswith('\t') or cur is None:
            if line and not line.startswith(('\t', ' ', '.L', 'Lloh', '#', '//', ';')) and ':' in line:
                cur = None
            continue
        text = line.strip()
        text = re.split(r'\s(?://|;)', text)[0] if arm else text.split('#')[0]
        text = text.strip()
        if not text or text.startswith('.'):
            continue
        cur.append(text)
    return out


# ---- The interpreter. A byte is a tuple:
#   ('in', reg, i)      byte i of an argument register at entry
#   ('stk', off)        the incoming stack, `off` from the stack pointer at the call
#   ('ref', base, off)  memory behind an incoming pointer `base` (('in', reg) or ('stk', off))
#   ('g', sym, off)     a global
#   ('a', addr, i)      byte i of an address: ('sp', d) (entry stack pointer + d), ('g', sym, off),
#                       ('p', base, off)
#   ('k', value)        a constant
#   ('sx',) / ('zx',)   a byte a sign or zero extension made
#   None                unknown

class Fail(Exception):
    pass


SX, ZX = ('sx',), ('zx',)
ZERO = (('k', 0), ZX)


def combine(a, b):
    """The bytes of `a | b` where, byte by byte, one side is zero."""
    return [y if x in ZERO else x if y in ZERO else None for x, y in zip(a, b)]


def widened(bs):
    return all(b in (SX, ZX) for b in bs)


def address_of(bs):
    """The address a register's bytes hold, or None."""
    if len(bs) < 8:
        return None
    b0 = bs[0]
    if b0 is None:
        return None
    if b0[0] == 'a' and all(b == ('a', b0[1], i) for i, b in enumerate(bs[:8])):
        return b0[1]
    if b0[0] == 'in' and all(b == ('in', b0[1], i) for i, b in enumerate(bs[:8])):
        return ('p', ('in', b0[1]), 0)
    if b0[0] == 'stk' and all(b == ('stk', b0[1] + i) for i, b in enumerate(bs[:8])):
        return ('p', ('stk', b0[1]), 0)
    if b0[0] == 'ref' and all(b == ('ref', b0[1], b0[2] + i) for i, b in enumerate(bs[:8])):
        return ('p', ('ref', b0[1], b0[2]), 0)
    return None


def offset(addr, d):
    if addr[0] == 'sp':
        return ('sp', addr[1] + d)
    return (addr[0], addr[1], addr[2] + d)


def addr_bytes(addr):
    return [('a', addr, i) for i in range(8)]


class Machine:
    def __init__(self, regs, ret_bytes):
        self.regs = regs                # name → list of bytes
        self.ret = ret_bytes            # what the call pushed below the arguments
        self.mem = {}                   # ('sp', d) / ('g', sym, off) / ('p', base, off) → byte
        self.calls = []                 # (regs, mem, sp) at each call
        self.x87 = []

    def read(self, addr, n):
        out = []
        for i in range(n):
            a = offset(addr, i)
            if a in self.mem:
                out.append(self.mem[a])
            elif a[0] == 'sp':
                off = a[1] - self.ret
                out.append(('stk', off) if off >= 0 else None)
            elif a[0] == 'g':
                out.append(('g', a[1], a[2]))
            else:
                out.append(('ref', a[1], a[2]))
        return out

    def write(self, addr, bs):
        for i, b in enumerate(bs):
            self.mem[offset(addr, i)] = b

    def sp(self, name):
        a = address_of(self.regs[name])
        if a is None or a[0] != 'sp':
            raise Fail(f'{name} is not a stack address')
        return a[1]


# x86-64

X86_GPRS = ['rax', 'rcx', 'rdx', 'rbx', 'rsp', 'rbp', 'rsi', 'rdi'] + [f'r{i}' for i in range(8, 16)]
X86_SUB = {}
for _i, _r in enumerate(X86_GPRS[:8]):
    _b = _r[1:]
    X86_SUB['e' + _b] = (_r, 4)
    X86_SUB[_b] = (_r, 2)
for _r, _l in zip(('rax', 'rcx', 'rdx', 'rbx'), 'acdb'):
    X86_SUB[_l + 'l'] = (_r, 1)
for _r in ('rsi', 'rdi', 'rsp', 'rbp'):
    X86_SUB[_r[1:] + 'l'] = (_r, 1)
for _i in range(8, 16):
    X86_SUB[f'r{_i}d'] = (f'r{_i}', 4)
    X86_SUB[f'r{_i}w'] = (f'r{_i}', 2)
    X86_SUB[f'r{_i}b'] = (f'r{_i}', 1)
for _r in X86_GPRS:
    X86_SUB[_r] = (_r, 8)
for _i in range(16):
    X86_SUB[f'xmm{_i}'] = (f'xmm{_i}', 16)
PTR = {'byte': 1, 'word': 2, 'dword': 4, 'qword': 8, 'xmmword': 16, 'tbyte': 10}


def x86_machine():
    regs = {r: [('in', r, i) for i in range(8)] for r in X86_GPRS}
    regs.update({f'xmm{i}': [('in', f'xmm{i}', j) for j in range(16)] for i in range(16)})
    regs['rsp'] = addr_bytes(('sp', 0))
    return Machine(regs, 8)


def x86_operand(m, text):
    """('reg', name, size) | ('mem', addr, size or None) | ('imm', value)."""
    text = text.strip()
    pm = re.match(r'(\w+) ptr (.*)', text)
    size = None
    if pm:
        size = PTR[pm.group(1)]
        text = pm.group(2)
    if text.startswith('['):
        addr = None
        disp = 0
        for sign, term in re.findall(r'([+-]?)\s*([^+\-\s\]]+)', text[1:-1]):
            term = term.strip()
            neg = sign == '-'
            if term == 'rip':
                continue
            if re.fullmatch(r'-?\d+|0x[0-9a-f]+', term):
                disp += -int(term, 0) if neg else int(term, 0)
                continue
            if addr is not None or neg:
                raise Fail(f'an index or a second base in {text}')
            if term in X86_SUB:
                addr = address_of(m.regs[X86_SUB[term][0]])
                if addr is None:
                    raise Fail(f'base {term} is no address')
            elif re.fullmatch(r'[A-Za-z_.$][\w.$]*', term):
                addr = ('g', term, 0)
            else:
                raise Fail(f'address term {term}')
        if addr is None:
            raise Fail(f'no base in {text}')
        return ('mem', offset(addr, disp), size)
    if text in X86_SUB:
        r, s = X86_SUB[text]
        return ('reg', r, s)
    if re.fullmatch(r'-?\d+|-?0x[0-9a-f]+', text):
        return ('imm', int(text, 0))
    raise Fail(f'operand {text}')


def const_bytes(value, n):
    return [('k', (value >> (8 * i)) & 0xff) for i in range(n)]


def x86_get(m, op, n):
    if op[0] == 'reg':
        return m.regs[op[1]][:n]
    if op[0] == 'mem':
        return m.read(op[1], n)
    return const_bytes(op[1], n)


def x86_set(m, op, bs, zero_upper=None):
    """Writes bytes to a register (a 32-bit GPR write clears the upper half) or memory."""
    if op[0] == 'mem':
        m.write(op[1], bs)
        return
    r = m.regs[op[1]]
    n = len(bs)
    keep = r[n:]
    if zero_upper is None:
        zero_upper = op[1].startswith('r') and op[2] == 4
    if zero_upper:
        keep = [('k', 0)] * len(keep)
    m.regs[op[1]] = list(bs) + keep


def step_x86(m, line):
    parts = line.split(None, 1)
    op = parts[0]
    args = [a for a in re.split(r',(?![^\[]*\])', parts[1])] if len(parts) > 1 else []
    ops = [x86_operand(m, a) for a in args] if op not in ('call', 'jmp') and not op.startswith('j') else []

    def size(o, default=None):
        return o[2] if o[0] in ('reg', 'mem') and o[2] else default

    if op in ('ret', 'retq'):
        return 'ret'
    if op == 'call':
        m.calls.append(({k: list(v) for k, v in m.regs.items()}, dict(m.mem), m.sp('rsp')))
        for r in ('rcx', 'rsi', 'rdi', 'r8', 'r9', 'r10', 'r11'):
            m.regs[r] = [None] * 8
        for r in ('rax', 'rdx'):
            m.regs[r] = [('ret', r, i) for i in range(8)]
        for i in range(16):
            m.regs[f'xmm{i}'] = [('ret', f'xmm{i}', j) for j in range(16)] if i < 2 else [None] * 16
        m.x87 = [[('ret', 'st0', i) for i in range(10)]]
        return None
    if op.startswith('j'):
        raise Fail('a branch')
    if op in ('mov', 'movabs'):
        d, s = ops
        n = size(d) or size(s)
        bs = x86_get(m, s, n)
        x86_set(m, d, bs)
    elif op in ('movzx', 'movsx', 'movsxd'):
        d, s = ops
        n = size(s)
        x86_set(m, d, x86_get(m, s, n) + [ZX if op == 'movzx' else SX] * (d[2] - n))
    elif op == 'lea':
        m.regs[ops[0][1]] = addr_bytes(ops[1][1])
    elif op == 'push':
        sp = m.sp('rsp') - 8
        m.write(('sp', sp), x86_get(m, ops[0], 8))
        m.regs['rsp'] = addr_bytes(('sp', sp))
    elif op == 'pop':
        sp = m.sp('rsp')
        x86_set(m, ops[0], m.read(('sp', sp), 8))
        m.regs['rsp'] = addr_bytes(('sp', sp + 8))
    elif op in ('sub', 'add') and ops[0] == ('reg', 'rsp', 8) and ops[1][0] == 'imm':
        sp = address_of(m.regs['rsp'])  # unknown after a realignment
        d = ops[1][1] if op == 'add' else -ops[1][1]
        m.regs['rsp'] = addr_bytes(offset(sp, d)) if sp else [None] * 8
    elif op in ('movss', 'movsd', 'movd', 'movq'):
        n = 4 if op in ('movss', 'movd') else 8
        d, s = ops
        bs = x86_get(m, s, n)
        if d[0] == 'mem':
            m.write(d[1], bs)
        elif d[1].startswith('xmm'):
            merge = op in ('movss', 'movsd') and s[0] == 'reg'
            m.regs[d[1]] = bs + (m.regs[d[1]][n:] if merge else [('k', 0)] * (16 - n))
        else:
            x86_set(m, d, bs, zero_upper=True)
    elif op in ('movaps', 'movups', 'movapd', 'movupd', 'movdqa', 'movdqu'):
        d, s = ops
        x86_set(m, d, x86_get(m, s, 16))
    elif op in ('movlps', 'movlpd', 'movhps', 'movhpd'):
        d, s = ops
        high = op.startswith('movh')
        if d[0] == 'mem':
            m.write(d[1], m.regs[s[1]][8:16] if high else m.regs[s[1]][:8])
        else:
            bs = x86_get(m, s, 8)
            r = m.regs[d[1]]
            m.regs[d[1]] = (r[:8] + bs) if high else (bs + r[8:])
    elif op == 'movlhps':
        d, s = ops
        m.regs[d[1]] = m.regs[d[1]][:8] + x86_get(m, s, 8)
    elif op in ('shr', 'sar') and len(ops) == 2 and ops[1][0] == 'imm' and ops[1][1] % 8 == 0:
        d, (_, k) = ops
        n = d[2]
        r = m.regs[d[1]][:n]
        fill = ('k', 0) if op == 'shr' else SX
        x86_set(m, d, r[k // 8:] + [fill] * (k // 8))
    elif op == 'shl' and len(ops) == 2 and ops[1][0] == 'imm' and ops[1][1] % 8 == 0:
        d, (_, k) = ops
        x86_set(m, d, ([('k', 0)] * (k // 8) + m.regs[d[1]][:d[2]])[:d[2]])
    elif op == 'or' and ops[1][0] != 'imm':
        d, s = ops
        x86_set(m, d, combine(x86_get(m, d, d[2]), x86_get(m, s, d[2])))
    elif op in ('xor', 'xorps', 'pxor') and ops[0] == ops[1]:
        x86_set(m, ops[0], [('k', 0)] * ops[0][2])
    elif op == 'fld' and ops[0][0] == 'mem':
        m.x87.insert(0, m.read(ops[0][1], 10))
    elif op == 'fstp' and ops[0][0] == 'mem':
        m.write(ops[0][1], m.x87.pop(0))
    elif op in ('nop', 'endbr64', 'vzeroupper'):
        pass
    elif op in X86_DEST_ONLY and len(ops) >= 2 and ops[0][0] == 'reg':
        m.regs[ops[0][1]] = [None] * len(m.regs[ops[0][1]])
    else:
        raise Fail('an unmodelled instruction')
    return None


# Instructions whose only effect the interpreter follows is on their first operand, a register:
# it becomes unknown. Anything else unmodelled stops the script.
X86_DEST_ONLY = {'add', 'sub', 'and', 'or', 'xor', 'shl', 'shr', 'sar', 'imul'}


# arm64

def arm_machine():
    regs = {f'x{i}': [('in', f'x{i}', j) for j in range(8)] for i in range(31)}
    regs.update({f'v{i}': [('in', f'v{i}', j) for j in range(16)] for i in range(32)})
    regs['sp'] = addr_bytes(('sp', 0))
    return Machine(regs, 0)


ARM_V = {'b': 1, 'h': 2, 's': 4, 'd': 8, 'q': 16}


def arm_reg(text):
    """(canonical, size) of a register name."""
    text = text.strip()
    if text in ('sp', 'wsp'):
        return ('sp', 8)
    if text in ('xzr', 'wzr'):
        return ('zr', 8 if text[0] == 'x' else 4)
    m = re.fullmatch(r'([xw])(\d+)', text)
    if m:
        return (f'x{m.group(2)}', 8 if m.group(1) == 'x' else 4)
    m = re.fullmatch(r'([bhsdq])(\d+)', text)
    if m:
        return (f'v{m.group(2)}', ARM_V[m.group(1)])
    m = re.fullmatch(r'v(\d+)\.(\d*)([bhsd])', text)
    if m:
        return (f'v{m.group(1)}', 16 if m.group(2) in ('16', '4', '2', '8') and
                int(m.group(2) or 1) * ARM_V[m.group(3)] == 16 else 8)
    return None


def arm_get(m, name, n):
    if name == 'zr':
        return [('k', 0)] * n
    return m.regs[name][:n]


def arm_set(m, name, bs):
    if name == 'zr':
        return
    full = 16 if name.startswith('v') else 8
    m.regs[name] = list(bs) + [('k', 0)] * (full - len(bs))


def arm_split(args):
    """Operands, keeping a bracketed address whole."""
    out, depth, cur = [], 0, ''
    for ch in args:
        if ch == '[':
            depth += 1
        elif ch == ']':
            depth -= 1
        if ch == ',' and depth == 0:
            out.append(cur.strip())
            cur = ''
        else:
            cur += ch
    if cur.strip():
        out.append(cur.strip())
    return out


def arm_imm(text):
    return int(text.strip().lstrip('#'), 0)


def arm_address(m, ops):
    """The address of a load or store's memory operand, applying writeback."""
    mem = ops[0]
    post = arm_imm(ops[1]) if len(ops) > 1 else 0
    pre = mem.endswith('!')
    inner = mem.rstrip('!').strip('[]')
    terms = [t.strip() for t in inner.split(',')]
    base_name = arm_reg(terms[0])[0]
    base = address_of(m.regs[base_name])
    if base is None:
        raise Fail(f'base {terms[0]} is no address')
    disp = 0
    for t in terms[1:]:
        if t.startswith('#'):
            disp += arm_imm(t)
        elif ':lo12:' in t or 'PAGEOFF' in t:
            sym = t.replace(':lo12:', '').replace('@PAGEOFF', '').lstrip('_')
            if base[0] != 'g' or base[1] != sym:
                raise Fail(f'page offset of {sym} on another base')
        else:
            raise Fail(f'address term {t}')
    addr = offset(base, disp)
    if pre:
        m.regs[base_name] = addr_bytes(addr)
    elif post:
        m.regs[base_name] = addr_bytes(offset(base, post))
    return addr


def step_arm(m, line):
    parts = line.split(None, 1)
    op = parts[0]
    ops = arm_split(parts[1]) if len(parts) > 1 else []
    if op == 'ret':
        return 'ret'
    if op == 'bl':
        m.calls.append(({k: list(v) for k, v in m.regs.items()}, dict(m.mem), m.sp('sp')))
        for i in list(range(19)) + [30]:
            m.regs[f'x{i}'] = [('ret', f'x{i}', j) for j in range(8)] if i < 8 else [None] * 8
        for i in list(range(8)) + list(range(16, 32)):
            m.regs[f'v{i}'] = [('ret', f'v{i}', j) for j in range(16)] if i < 8 else [None] * 16
        return None
    if op in ('b', 'br', 'cbz', 'cbnz', 'tbz', 'tbnz') or op.startswith('b.'):
        raise Fail('a branch')
    regs = [arm_reg(o) for o in ops]
    if op in ('ldr', 'ldur', 'ldrb', 'ldrh', 'ldrsb', 'ldrsh', 'ldrsw', 'ldurb', 'ldurh', 'ldursb', 'ldursh', 'ldursw'):
        name, size = regs[0]
        n = {'b': 1, 'h': 2, 'w': 4}.get(op[-1], size) if op not in ('ldr', 'ldur') else size
        bs = m.read(arm_address(m, ops[1:]), n)
        if n < size:
            bs += [SX if 'ldrs' in op or 'ldurs' in op else ZX] * (size - n)
        arm_set(m, name, bs)
    elif op in ('str', 'stur', 'strb', 'strh', 'sturb', 'sturh'):
        name, size = regs[0]
        n = {'b': 1, 'h': 2}.get(op[-1], size) if op not in ('str', 'stur') else size
        m.write(arm_address(m, ops[1:]), arm_get(m, name, n))
    elif op in ('ldp', 'stp'):
        (r1, size), (r2, _) = regs[0], regs[1]
        addr = arm_address(m, ops[2:])
        if op == 'ldp':
            a, b = m.read(addr, size), m.read(offset(addr, size), size)
            arm_set(m, r1, a)
            arm_set(m, r2, b)
        else:
            m.write(addr, arm_get(m, r1, size))
            m.write(offset(addr, size), arm_get(m, r2, size))
    elif op == 'adrp':
        sym = ops[1].replace('@PAGE', '').lstrip('_')
        m.regs[regs[0][0]] = addr_bytes(('g', sym, 0))
    elif op in ('add', 'sub') and regs[1] is not None and len(ops) == 3 and regs[2] is None:
        base = address_of(m.regs[regs[1][0]]) if regs[1][0] != 'zr' else None
        t = ops[2]
        if ':lo12:' in t or 'PAGEOFF' in t:
            m.regs[regs[0][0]] = addr_bytes(base)
        elif base is not None and t.startswith('#'):
            d = arm_imm(t)
            m.regs[regs[0][0]] = addr_bytes(offset(base, d if op == 'add' else -d))
        else:
            arm_set(m, regs[0][0], [None] * regs[0][1])
    elif op in ('mov', 'fmov', 'orr') and len(ops) == 2 and regs[0] and regs[1]:
        (d, dn), (s, sn) = regs
        if ops[0].startswith('v') and '[' in ops[0]:
            raise Fail('an element move')
        n = min(dn, sn)
        if s == 'sp' or d == 'sp':
            m.regs[d] = list(m.regs[s])
        else:
            arm_set(m, d, arm_get(m, s, n))
    elif op in ('mov', 'movz', 'fmov') and len(ops) == 2 and regs[0] and ops[1].startswith('#'):
        name, size = regs[0]
        try:
            arm_set(m, name, const_bytes(arm_imm(ops[1]), size))
        except ValueError:
            arm_set(m, name, [None] * size)
    elif op in ('lsr', 'asr') and ops[2].startswith('#') and arm_imm(ops[2]) % 8 == 0:
        (d, n), (s, _) = regs[0], regs[1]
        k = arm_imm(ops[2]) // 8
        fill = ('k', 0) if op == 'lsr' else SX
        arm_set(m, d, arm_get(m, s, n)[k:] + [fill] * k)
    elif op == 'ubfx' and arm_imm(ops[2]) % 8 == 0 and arm_imm(ops[3]) % 8 == 0:
        # Clang 18 and 19 move whole bytes down with this where 21 and later use `lsr`.
        (d, n), (s, _) = regs[0], regs[1]
        k, w = arm_imm(ops[2]) // 8, arm_imm(ops[3]) // 8
        arm_set(m, d, arm_get(m, s, n)[k:k + w] + [('k', 0)] * (n - w))
    elif op in ('sxtb', 'sxth', 'sxtw', 'uxtb', 'uxth'):
        (d, n), (s, _) = regs[0], regs[1]
        w = {'b': 1, 'h': 2, 'w': 4}[op[-1]]
        arm_set(m, d, arm_get(m, s, w) + [SX if op[0] == 's' else ZX] * (n - w))
    elif op == 'and' and len(ops) == 3 and ops[2] in ('#0xff', '#0xffff'):
        (d, n), (s, _) = regs[0], regs[1]
        w = 1 if ops[2] == '#0xff' else 2
        arm_set(m, d, arm_get(m, s, w) + [ZX] * (n - w))
    elif op == 'nop':
        pass
    elif op in ARM_DEST_ONLY and len(ops) >= 2 and regs[0]:
        arm_set(m, regs[0][0], [None] * (16 if regs[0][0].startswith('v') else 8))
    else:
        raise Fail('an unmodelled instruction')
    return None


ARM_DEST_ONLY = {'add', 'sub', 'and', 'orr', 'eor', 'lsl', 'lsr', 'asr', 'mov', 'movk', 'fmov', 'ubfx', 'sbfx',
                 'bfi', 'bfxil'}


# ---- Reading the result

ARGS = {
    'sysv': (['rdi', 'rsi', 'rdx', 'rcx', 'r8', 'r9'], [f'xmm{i}' for i in range(8)]),
    'win64': (['rcx', 'rdx', 'r8', 'r9'], [f'xmm{i}' for i in range(4)]),
    'aapcs64': ([f'x{i}' for i in range(8)], [f'v{i}' for i in range(8)]),
    'win_arm64': ([f'x{i}' for i in range(8)], [f'v{i}' for i in range(8)]),
    'android_arm64': ([f'x{i}' for i in range(8)], [f'v{i}' for i in range(8)]),
    'android_x86_64': (['rdi', 'rsi', 'rdx', 'rcx', 'r8', 'r9'], [f'xmm{i}' for i in range(8)]),
    'apple_arm64': ([f'x{i}' for i in range(8)], [f'v{i}' for i in range(8)]),
}
RETS = {
    'sysv': ['rax', 'rdx', 'xmm0', 'xmm1'],
    'win64': ['rax', 'xmm0'],
    'aapcs64': ['x0', 'x1'] + [f'v{i}' for i in range(4)],
    'win_arm64': ['x0', 'x1'] + [f'v{i}' for i in range(4)],
    'android_arm64': ['x0', 'x1'] + [f'v{i}' for i in range(4)],
    'android_x86_64': ['rax', 'rdx', 'xmm0', 'xmm1'],
    'apple_arm64': ['x0', 'x1'] + [f'v{i}' for i in range(4)],
}


def significant(conv, kind, size):
    """The bytes of a leaf the table follows: an x87 `long double` holds ten, AAPCS64's quad sixteen."""
    return 10 if conv == 'sysv' and kind == 'f' and size == 16 else size


def find_in(regs, want):
    """`reg+k` for each register whose bytes from k are `want`."""
    out = []
    for name, bs in regs.items():
        for k in range(len(bs) - len(want) + 1):
            if bs[k:k + len(want)] == want:
                out.append(f'{name}+{k}')
                break
    return out


def place_of(bs):
    """Where a leaf's bytes arrived, as the table spells it, or ('ref', base)."""
    if any(b is None for b in bs):
        raise Fail(f'an unknown byte in {bs}')
    b0 = bs[0]
    if b0[0] == 'ref':
        if bs != [('ref', b0[1], b0[2] + i) for i in range(len(bs))]:
            raise Fail(f'bytes behind mixed pointers: {bs}')
        return ('ref', b0[1])
    runs = []  # [place, length], each a run of consecutive bytes from one place
    for b in bs:
        if b[0] == 'in':
            key, at = b[1], b[2]
        elif b[0] == 'stk':
            key, at = 'stack', b[1]
        else:
            raise Fail(f'bytes from {b}')
        if runs and runs[-1][0] == key and runs[-1][1] + runs[-1][2] == at:
            runs[-1][2] += 1
        else:
            runs.append([key, at, 1])
    if len(runs) == 1:
        return f'{runs[0][0]}+{runs[0][1]}'
    # A leaf split across registers: each piece with its length.
    return ','.join(f'{k}+{at}:{n}' for k, at, n in runs)


def base_name(base):
    return base[1] if base[0] == 'in' else f'stack+{base[1]}'


def stack_end(place, size):
    m = re.match(r'stack\+(\d+)$', place)
    return int(m.group(1)) + size if m else 0


def carried(t):
    """The leaves whose bytes the table follows: all but an unnamed bit-field's, which hold nothing."""
    return [leaf for leaf in layout(t)[2] if leaf[1] != 'n']


def read_callee(conv, case, m, final, caller):
    n = case.name
    lines, end = [], 0
    for i, t in enumerate(case.args):
        leaves = carried(t)
        g = f'g_{n}_{i}'
        places = []
        ref = None
        for off, kind, size in leaves:
            bs = [m.mem.get(('g', g, off + j)) for j in range(significant(conv, kind, size))]
            p = place_of(bs)
            if isinstance(p, tuple):
                if ref not in (None, p[1]):
                    raise Fail('a record behind two pointers')
                ref = p[1]
                continue
            if subword(t):
                upper = [m.mem.get(('g', g, j)) for j in range(size, 4)]
                b0 = bs[0]
                if not widened(upper):
                    following = [('in', b0[1], b0[2] + j) if b0[0] == 'in' else ('stk', b0[1] + j)
                                 for j in range(size, 4)]
                    if upper != following:
                        raise Fail(f'a sub-word argument widened from {upper}')
                    p += '!s' if kind == 'i' else '!z'
            places.append(f'{off}={p}')
            end = max(end, stack_end(p.split('!')[0], significant(conv, kind, size)))
        if ref is not None:
            places = [f'ref {base_name(ref)}']
            if ref[0] == 'stk':
                end = max(end, ref[1] + 8)
        lines.append('arg ' + ' '.join(places))
    lines.append('ret ' + read_result(conv, case, m, final, caller))
    return lines, end


def read_result(conv, case, m, final, caller):
    t = case.ret
    if t is None:
        return 'none'
    leaves = carried(t)
    if subword(t):
        first = ARGS[conv][0][0]
        reg = RETS[conv][0]
        size = SCALARS[t][1]
        bs = final[reg]
        if bs[:size] != [('in', first, j) for j in range(size)]:
            raise Fail('a sub-word result from elsewhere')
        upper = bs[size:4]
        if widened(upper):
            return f'0={reg}+0' + ('!s' if SCALARS[t][2] == 'i' else '!z')
        if upper == [('in', first, j) for j in range(size, 4)]:
            return f'0={reg}+0'
        raise Fail(f'a sub-word result widened from {upper}')
    g = f'g_{case.name}_r'
    # Written through a hidden address?
    bases = {k[1] for k, v in m.mem.items() if k[0] == 'p' and v == ('g', g, k[2])}
    if bases:
        if len(bases) != 1:
            raise Fail('a result through two addresses')
        base = bases.pop()
        for off, kind, size in leaves:
            for j in range(significant(conv, kind, size)):
                if m.mem.get(('p', base, off + j)) != ('g', g, off + j):
                    raise Fail('a result written in part')
        echo = [r for r in RETS[conv][:1] if final[r][:8] == [('in', base[1], j) for j in range(8)]]
        return f'ref {base_name(base)}' + (f' echo {echo[0]}' if echo else '')
    # In registers: where the caller reads them.
    c = run(conv, caller, f'c_{case.name}')
    places = []
    for off, kind, size in leaves:
        bs = [c.mem.get(('g', g, off + j)) for j in range(significant(conv, kind, size))]
        b0 = bs[0]
        if b0 is None or b0[0] != 'ret' or bs != [('ret', b0[1], b0[2] + j) for j in range(len(bs))]:
            raise Fail(f'result leaf {off} from {bs}')
        places.append(f'{off}={b0[1]}+{b0[2]}')
    return ' '.join(places)


def read_caller(conv, case, m):
    if len(m.calls) != 1:
        raise Fail(f'{len(m.calls)} calls')
    regs, mem, sp = m.calls[0]
    gpr, fpr = ARGS[conv]
    argregs = {r: regs[r] for r in gpr + fpr}
    lines, end = [], 0
    for i, t in enumerate(case.args):
        leaves = carried(t)
        g = f'g_{case.name}_{i}'
        # The address of a whole copy first: the copy itself may sit at the bottom of the frame.
        ref = by_reference(conv, argregs, mem, sp, g, leaves)
        if ref is not None:
            lines.append(f'arg ref {ref}')
            if ref.startswith('stack+'):
                end = max(end, int(ref[6:]) + 8)
            continue
        places = []
        for off, kind, size in leaves:
            want = [('g', g, off + j) for j in range(significant(conv, kind, size))]
            found = find_in(argregs, want)
            stacked = [f'stack+{d[0] - sp}' for (kind_, *d), b in mem.items()
                       if kind_ == 'sp' and b == want[0] and d[0] >= sp and
                       all(mem.get(('sp', d[0] + j)) == w for j, w in enumerate(want))]
            if stacked:
                # A register beside it is a scratch copy on the way there.
                found = stacked
                end = max(end, int(stacked[0][6:]) + len(want))
            elif len(found) > 1 and not (conv == 'win64' and len(found) == 2 and slot_pair(found)):
                raise Fail(f'leaf {off} of argument {i} in {found}')
            if not found:
                raise Fail(f'leaf {off} of argument {i} found nowhere')
            places.append(f'{off}=' + '|'.join(sorted(found)))
        lines.append('arg ' + ' '.join(places))
    lines.append('ret none')
    al = regs['rax'][0] if conv in ('sysv', 'android_x86_64') else None
    return lines, end, al


def slot_pair(found):
    """Win64: one argument slot's XMM and GPR."""
    names = sorted(f.split('+')[0] for f in found)
    return names[1].startswith('xmm') and ARGS['win64'][0].index(names[0]) == int(names[1][3:])


def by_reference(conv, argregs, mem, sp, g, leaves):
    """Where the address of a copy of global `g` travels."""
    def holds_copy(addr):
        return addr is not None and addr[0] == 'sp' and all(
            mem.get(('sp', addr[1] + off + j)) == ('g', g, off + j)
            for off, kind, size in leaves for j in range(significant(conv, kind, size)))
    for name, bs in argregs.items():
        if holds_copy(address_of(bs)):
            return name
    for (k, d) in sorted(x for x in mem if x[0] == 'sp'):
        if d >= sp and holds_copy(address_of([mem.get(('sp', d + j)) for j in range(8)])):
            return f'stack+{d - sp}'
    return None


def run(conv, funcs, name):
    """The machine after running function `name` to its return."""
    arm = conv in ARM
    body = funcs.get(name)
    if body is None:
        raise Fail(f'no function {name} in the assembly')
    m = arm_machine() if arm else x86_machine()
    for line in body:
        try:
            if (step_arm if arm else step_x86)(m, line) == 'ret':
                m.final = {k: list(v) for k, v in m.regs.items()}
                return m
        except Fail as e:
            raise Fail(f'{name}: {e} at `{line}`\n  ' + '\n  '.join(body))
        except (KeyError, IndexError, ValueError, TypeError) as e:
            raise Fail(f'{name}: {type(e).__name__} {e} at `{line}`\n  ' + '\n  '.join(body))
    raise Fail(f'{name}: no return')


def table(conv, clang='clang', *, triple=None):
    arm = conv in ARM
    cases = [c for c in CASES if c.only is None or conv in c.only]
    with tempfile.TemporaryDirectory(prefix='c-abi-tables.') as scratch:
        asm = compile_asm(conv, emit_c(conv, cases), scratch, clang, triple or TARGETS[conv])
    funcs = functions(asm, arm)
    blocks = []
    for case in cases:
        try:
            m = run(conv, funcs, f'f_{case.name}')
            al = None
            if case.named is not None:
                lines, end, al = read_caller(conv, case, m)
            else:
                lines, end = read_callee(conv, case, m, m.final, funcs)
        except Fail as e:
            sys.exit(f'{conv} {case.name}: {e}')
        stack = -(-end // 8) * 8
        if conv == 'win64':
            stack = max(stack, 32)
        lines.append(f'stack {stack}')
        if al is not None:
            if al[0] != 'k':
                sys.exit(f'{conv} {case.name}: al is {al}')
            lines.append(f'al {al[1]}')
        blocks.append('\n'.join([f'case {case.name}', f'sig {case.sig()}'] + lines) + '\n')
    header = (f'# Where Clang ({TARGETS[conv]}) passes each leaf. Written by c_abi_tables.py,\n'
              '# which documents the format; never edit by hand.\n\n')
    return header + '\n'.join(blocks)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--check', action='store_true', help='compare only; exit 1 on a difference')
    parser.add_argument('--clang', default='clang', help='the Clang to ask (default: the one on PATH)')
    parser.add_argument('conventions', nargs='*', default=list(TARGETS), help='default: all')
    args = parser.parse_args()
    stale = []
    for conv in args.conventions:
        text = table(conv, args.clang)
        path = os.path.join(TABLES, f'{conv}.txt')
        old = open(path).read() if os.path.exists(path) else None
        if old == text:
            continue
        if args.check:
            stale.append(path)
        else:
            os.makedirs(TABLES, exist_ok=True)
            with open(path, 'w') as f:
                f.write(text)
            print(f'wrote {os.path.relpath(path, ROOT)}')
    if stale:
        sys.exit('stale: ' + ', '.join(os.path.relpath(p, ROOT) for p in stale))


if __name__ == '__main__':
    main()
