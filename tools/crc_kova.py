#!/usr/bin/env python3
"""Write std's CRC instruction loops and their fixed-length shifts together."""
from pathlib import Path

OUTPUT = Path(__file__).resolve().parents[1] / 'lib/std/checksum/streams.kova'
POLYS = {'IEEE': 0xedb88320, 'CASTAGNOLI': 0x82f63b78}
SPANS = (8192, 256)
REGISTERS = 'abcd'
ROW = 32  # bytes per register, per trip


def shifts(poly, span):
    # The effect of advancing each register bit across span zero bytes. Linearity
    # gives the table for groups of four bits without another polynomial division.
    for shift in range(0, 32, 4):
        row = [0]
        for bit in range(shift, shift + 4):
            x = 1 << bit
            for _ in range(span * 8):
                x = (x >> 1) ^ (poly if x & 1 else 0)
            row += [v ^ x for v in row]
        yield from row


def blocks(step, poly, span):
    size = len(REGISTERS) * span
    # One slice check covers every word of a row, including the last stream.
    yield f'''    for bytes.len() -% at >= {size} {{
        let block: []u8 = bytes[at..<(at +% {size})]'''
    for reg in REGISTERS[1:]:
        yield f'        var {reg}: u32 = 0'
    yield f'''        for i in 0..<{span // ROW} {{
            let j: usize = i *% {ROW}
            let row: []u8 = block[j..<(j +% {size - span + ROW})]'''
    for offset in range(0, ROW, 8):
        for i, reg in enumerate(REGISTERS):
            start = i * span + offset
            word = f'u64.from_little_endian(row[{start or ""}..<{start + 8}])'
            yield f'            {reg} = {step}_u64({reg}, {word})'
    yield '        }'
    for reg in REGISTERS[1:]:
        yield f'        a = advance(a, {poly}_{span}) ^ {reg}'
    yield f'        at +%= {size}\n    }}'


def source():
    yield '''// Generated from one loop for both processors and polynomials. Four independent CRC registers hide
// the latency of a word update. Adapted from Mark Adler's crc32c.c (LICENSE-ADLER).
import std::cpu::arm64
import std::cpu::x86_64'''
    for arch, mark, name, op, poly in [('arm64', 'crc32', 'arm_ieee', 'crc32', 'IEEE'),
                                       ('arm64', 'crc32', 'arm_castagnoli', 'crc32c', 'CASTAGNOLI'),
                                       ('x86_64', 'sse42', 'x86_castagnoli', 'crc32c', 'CASTAGNOLI')]:
        step = f'{arch}::{op}'
        yield f'''
#cpu({arch}::{mark})
fn {name}(state: u32, bytes: []u8) u32 {{
    var a: u32 = state
    var at: usize = 0'''
        for span in SPANS:
            yield from blocks(step, poly, span)
        yield f'''    let rest: []u8 = bytes[at..]
    let words: usize = rest.len() / 8
    for i in 0..<words {{
        let j: usize = i *% 8
        a = {step}_u64(a, u64.from_little_endian(rest[j..<(j +% 8)]))
    }}
    for byte in bytes[(bytes.len() & ~7)..] {{
        a = {step}_u8(a, byte)
    }}
    return a
}}'''
    for name, poly in POLYS.items():
        for span in SPANS:
            yield f'\nconst {name}_{span}: [128]u32 = ['
            for x in shifts(poly, span):
                yield f'    0x{x:08X},'
            yield ']'


if __name__ == '__main__':
    OUTPUT.write_text('\n'.join(source()) + '\n')
