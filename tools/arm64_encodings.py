#!/usr/bin/env python3
"""Writes the word of each row of the arm64 encoder's test table (`table` in
src/native/arm64/encode.zig) as the pinned Zig's assembler gives it: every row's text is
assembled in one file with `zig cc -target aarch64-linux -c`, and the word at the row's place in
`.text` replaces the row's hex word. The unit test there checks the encoder against the words.

Run from anywhere: `python3 tools/arm64_encodings.py` rewrites the words in place; `--check` only
compares and exits 1 on a difference. It needs the pinned Zig on PATH. Add a row by writing its
text with any word (`0x0`) and its case in `encodeRow`, then run this.
"""

import argparse
import os
import re
import struct
import subprocess
import sys
import tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SOURCE = os.path.join(ROOT, 'src', 'native', 'arm64', 'encode.zig')
ROW = re.compile(r'^(\s*\.\{ ")([^"]+)(", )(0x[0-9a-f]+)( \},)$')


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
        src, obj = os.path.join(tmp, 't.s'), os.path.join(tmp, 't.o')
        with open(src, 'w') as f:
            f.write('.text\n' + ''.join(text + '\n' for text in rows))
        subprocess.run(['zig', 'cc', '-target', 'aarch64-linux', '-c', src, '-o', obj], check=True)
        with open(obj, 'rb') as f:
            code = text_section(f.read())
    if len(code) != 4 * len(rows):
        sys.exit(f'arm64_encodings: {len(rows)} rows assembled to {len(code)} bytes, not one word each')
    return [struct.unpack_from('<I', code, 4 * i)[0] for i in range(len(rows))]


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('--check', action='store_true', help='compare only; exit 1 on a difference')
    args = parser.parse_args()
    with open(SOURCE) as f:
        lines = f.read().split('\n')
    start = lines.index('pub const table = [_]struct { []const u8, u32 }{')
    end = lines.index('};', start)
    rows = [(i, ROW.match(lines[i])) for i in range(start + 1, end)]
    bad = [lines[i] for i, m in rows if not m]
    if bad:
        sys.exit('arm64_encodings: not a table row: ' + bad[0])
    words = assemble([m.group(2) for _, m in rows])
    differ = 0
    for (i, m), word in zip(rows, words):
        if int(m.group(4), 16) != word:
            differ += 1
            print(f'{m.group(2)}: table {m.group(4)}, assembler 0x{word:08x}')
            lines[i] = m.group(1) + m.group(2) + m.group(3) + f'0x{word:08x}' + m.group(5)
    if args.check:
        return 1 if differ else 0
    if differ:
        with open(SOURCE, 'w') as f:
            f.write('\n'.join(lines))
    return 0


if __name__ == '__main__':
    sys.exit(main())
