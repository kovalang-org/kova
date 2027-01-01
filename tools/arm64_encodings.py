#!/usr/bin/env python3
"""Compare arm64 instruction words with LLVM's integrated assembler.

Run with --check to verify the Kova vectors, and that they reach every instruction
method of the encoder and every choice its operands offer. Without --check, update
only the words in the Kova expect_word calls.
"""

import argparse
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'src/abi/arm_encode.test.kova'
ENCODER = ROOT / 'src/abi/arm_encode.kova'
METHOD = re.compile(r'^pub fn \(\w+: mut ArmEncoder\)->(\w+)\(', re.M)
CHOICES = re.compile(r'^pub enum (Arm\w+)[^{\n]*\{\n(.*?)^\}', re.M | re.S)
# `word` takes the bits as they are, `splice` whole finished code. `shift_imm` and `extend` write `bitfield`'s forms.
# A condition is one four-bit field, and an error is no operand.
UNLISTED = {'word', 'splice', 'bitfield', 'ArmCondition', 'ArmPatchError'}
ROW = re.compile(r'    e\.expect_word\((0x[0-9a-f]+), "([^"]+)"\)')


def text_section(obj):
    """The bytes of `.text` in a little-endian ELF64 relocatable."""
    shoff, = struct.unpack_from('<Q', obj, 0x28)
    shentsize, shnum, shstrndx = struct.unpack_from('<HHH', obj, 0x3a)
    def header(i):
        return struct.unpack_from('<IIQQQQIIQQ', obj, shoff + i * shentsize)
    names = header(shstrndx)[4]
    for i in range(shnum):
        name, _, _, _, offset, size, *_ = header(i)
        end = obj.index(b'\0', names + name)
        if obj[names + name:end] == b'.text':
            return obj[offset:offset + size]
    sys.exit('arm64_encodings: no .text in the assembled object')


def assemble(rows):
    with tempfile.TemporaryDirectory() as tmp:
        src, obj = Path(tmp) / 't.s', Path(tmp) / 't.o'
        # Enable the optional extension only for its own vectors.
        def instruction(text):
            if text.startswith('crc32'):
                return f'.arch_extension crc\n{text}\n.arch_extension nocrc\n'
            return text + '\n'
        src.write_text('.text\n' + ''.join(map(instruction, rows)))
        # Assemble the examples for Armv8.0. This checks the listed instructions, not every word that the
        # selector can supply to vector_op or that the linker can write directly.
        subprocess.run(['clang', '-target', 'aarch64-linux', '-march=armv8-a', '-fintegrated-as', '-c', src, '-o', obj], check=True)
        code = text_section(obj.read_bytes())
    if len(code) != 4 * len(rows):
        sys.exit(f'arm64_encodings: {len(rows)} rows assembled to {len(code)} bytes, not one word each')
    return [struct.unpack_from('<I', code, 4 * i)[0] for i in range(len(rows))]


def uncovered(encoder, vectors):
    """The encoder's instruction methods, and the variants of its operand enums, no vector names."""
    methods = METHOD.findall(encoder)
    enums = CHOICES.findall(encoder)
    if not methods or not enums:
        sys.exit(f'{ENCODER}: no instruction methods or operand enums')
    for name in methods:
        if name not in UNLISTED and f'e->{name}(' not in vectors:
            yield name
    for enum, body in enums:
        for variant in re.findall(r'^    (\w+)', body, re.M):
            if enum not in UNLISTED and not re.search(rf'\b{enum}\.{variant}\b', vectors):
                yield f'{enum}.{variant}'


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='compare only; exit 1 on a difference')
    args = parser.parse_args(argv)
    lines = SOURCE.read_text().split('\n')
    rows = {}
    for i, line in enumerate(lines):
        if '.expect_word(' in line and not line.startswith('fn '):
            match = ROW.fullmatch(line)
            if not match:
                sys.exit(f'{SOURCE}:{i + 1}: not an instruction vector: {line}')
            rows[i] = match
    if not rows:
        sys.exit('arm64_encodings: no instruction vectors')
    words = assemble([m[2] for m in rows.values()])
    differ = False
    for (i, match), word in zip(rows.items(), words):
        if int(match[1], 16) != word:
            differ = True
            print(f'{SOURCE}:{i + 1}: {match[2]}: expected {match[1]}, assembler 0x{word:08x}')
            lines[i] = lines[i].replace(match[1], f'0x{word:08x}', 1)
    if args.check:
        missing = list(uncovered(ENCODER.read_text(), '\n'.join(lines)))
        for name in missing:
            print(f'{SOURCE}: no instruction vector for {name}')
        return int(differ or bool(missing))
    if differ:
        SOURCE.write_text('\n'.join(lines))
    return 0


if __name__ == '__main__':
    sys.exit(main())
