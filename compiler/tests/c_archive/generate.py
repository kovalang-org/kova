#!/usr/bin/env python3
"""Capture a Zig-built C library at the archiver boundary and record symbol witnesses."""
import os
from pathlib import Path
import struct
import subprocess
import sys


AR = '/usr/bin/ar'
LIB = 'archive_witness_library'
MEMBER = f'{LIB}-reached.o'
ENV = {'PATH': '/usr/bin:/bin', 'LC_ALL': 'C'}


def run(*args, env=ENV):
    result = subprocess.run(args, env=env, capture_output=True)
    if result.returncode:
        raise SystemExit(f'{args}: exit {result.returncode}\n{result.stdout!r}\n{result.stderr!r}')
    return result.stdout


def script(path, text):
    path.write_text('#!/bin/sh\n' + text)
    path.chmod(0o755)


def library(root, kova):
    pkg = root / 'package'
    (pkg / 'src/api').mkdir(parents=True)
    (pkg / 'kova.toml').write_text(f'name = "{LIB}"\nversion = "0.1.0"\npublic = ["api"]\n')
    (pkg / 'src/api/api.kova').write_text('export fn archive_witness(x: i32) i32 {\n    return x + 7\n}\n')
    tools = root / 'observe'
    tools.mkdir()
    script(tools / 'ar', f'''test "$#" = 3 && test "$1" = rcsD || exit 97
/usr/bin/cp "$3" "$CAPTURE/${{3##*/}}" || exit 98
exec {AR} "$@"
''')
    for label in ('library', 'repeat'):
        work = root / label
        (work / 'inputs').mkdir(parents=True)
        (work / 'tmp').mkdir()
        env = ENV | dict(PATH=f'{tools}:/usr/bin:/bin', CC='/usr/bin/gcc', HOME=str(work),
                         TMPDIR=str(work / 'tmp'), CAPTURE=str(work / 'inputs'), KOVA_INTERNAL_NO_STD_PACK='1')
        run(kova, 'build', f'--out-dir={work}', pkg, env=env)
        (work / f'lib{LIB}.a').rename(work / 'reference.a')
    for file in ('reference.a', f'inputs/{MEMBER}'):
        if (root / 'library' / file).read_bytes() != (root / 'repeat' / file).read_bytes():
            raise SystemExit(f'library: Zig self-control differs for {file}')


def archive_rows(work):
    archive = work / 'reference.a'
    members = run(AR, 't', archive).splitlines()
    if not members:
        raise SystemExit(f'{archive}: no reference members')
    (work / 'members').write_bytes(b''.join(n + b'\n' for n in members))
    for i, name in enumerate(members):
        (work / f'member-{i}').write_bytes(run(AR, 'p', archive, os.fsdecode(name)))


def elf_rows(path):
    # readelf exposes native symbol-table order, binding and section even
    # for GNU unique and hidden symbols; nm usually sorts by name.
    rows = []
    for line in run('/usr/bin/readelf', '--wide', '--symbols', path).splitlines():
        columns = line.split(maxsplit=7)
        if not columns or not columns[0].rstrip(b':').isdigit() or columns[4] == b'LOCAL':
            continue
        kind = {b'UND': b'undefined', b'COM': b'common'}.get(columns[6])
        if kind is None:
            kind = b'strong' if columns[4] == b'GLOBAL' else b'weak'
        rows.append(kind + b'\t' + columns[7] + b'\n')
    if not rows:
        raise SystemExit(f'{path}: no external symbols')
    return b''.join(rows)


ELF_SOURCE = '''\
.data
.local local_name
local_name: .long 1
.globl strong_name
strong_name: .quad needed_name
.comm common_name,4,4
.weak weak_name
weak_name: .long 2
.globl unique_name
.type unique_name,@gnu_unique_object
unique_name: .long 3
.globl hidden_name
.hidden hidden_name
hidden_name: .long 4
.globl absolute_name
.set absolute_name, 5
'''


def multi(root):
    work = root / 'multi'
    inputs = work / 'inputs'
    inputs.mkdir(parents=True)
    source = work / 'symbols.s'
    source.write_text(ELF_SOURCE)
    first = inputs / 'z_long_member_for_symbol_kinds.o'
    last = inputs / 'a.o'
    run('/usr/bin/gcc', '-c', source, '-o', first)
    source.write_text('.globl last_name\nlast_name: .byte 0\n')
    run('/usr/bin/gcc', '-c', source, '-o', last)
    middle = inputs / 'odd'
    middle.write_bytes(b'odd')
    members = (first, middle, last)
    for member in members:
        member.chmod(0o644)
        os.utime(member, (946684800, 946684800))
    run(AR, 'rcsD', work / 'reference.a', *members)
    # Give the port identical payloads with different mode bits and mtimes.
    for member in members:
        member.chmod(0o640)
        os.utime(member, (978307200, 978307200))


def macho():
    # LC_SYMTAB only. These nlist cases mirror the Zig C-name reader's
    # vectors, including private externs, prebound and non-C spellings.
    entries = [
        ('_strong', 0x0f, 0, 0), ('_used', 0x01, 0, 0), ('_weak', 0x0f, 0x80, 0),
        ('_common', 0x01, 0, 4), ('ltmp0', 0x0f, 0, 0), ('_local', 0x0e, 0, 0),
        ('_hidden', 0x1f, 0, 0), ('_debug', 0x25, 0, 0), ('_prebound', 0x0d, 0, 4096),
        ('_maybe', 0x01, 0x40, 0),
    ]
    strings, symbols = bytearray(b'\0'), bytearray()
    for name, kind, desc, value in entries:
        symbols += struct.pack('<IBBHQ', len(strings), kind, 1, desc, value)
        strings += name.encode() + b'\0'
    header = (0xfeedfacf, 0x0100000c, 0, 1, 1, 24, 0, 0)
    command = (2, 24, 56, len(entries), 56 + len(symbols), len(strings))
    return struct.pack('<14I', *header, *command) + symbols + strings


def object_rows(root):
    folder = root / 'objects'
    folder.mkdir()

    def witness(key, data, rows):
        (folder / f'{key}.o').write_bytes(data)
        (folder / f'{key}.rows').write_bytes(rows)

    for name, path in [('library', f'library/inputs/{MEMBER}'), ('elf', 'multi/inputs/z_long_member_for_symbol_kinds.o')]:
        path = root / path
        witness(name, path.read_bytes(), b'ok\n' + elf_rows(path))
    elf = (folder / 'elf.o').read_bytes()
    witness('short-elf', elf[:-1], b'invalid\n')
    # A sectionless ELF object has an empty symbol table.
    bare = bytearray(elf[:64])
    struct.pack_into('<Q', bare, 40, 0)
    struct.pack_into('<HH', bare, 60, 0, 0)
    witness('bare-elf', bare, b'ok\n')
    real = bytes.fromhex(Path(__file__).with_name('arm64-macho.hex').read_text())
    # Captured from Go's debug/macho in nlist order, not from the Kova reader.
    witness('arm64-macho', real, b'ok\nstrong\thidden\nstrong\tstrong\nweak\tweak\nstrong\tweak_import\n'
            b'undefined\timported\nundefined\tmaybe\ncommon\ttentative\n')
    mo = macho()
    witness('macho', mo, b'ok\nstrong\tstrong\nundefined\tused\nweak\tweak\ncommon\tcommon\n'
            b'strong\thidden\nundefined\tprebound\nundefined\tmaybe\n')
    witness('short-macho', mo[:-1], b'invalid\n')
    witness('bad-name-macho', mo[:56] + b'\xff' * 4 + mo[60:], b'invalid\n')
    witness('bare-macho', mo[:16] + b'\0' * 8 + mo[24:32], b'ok\n')


root, kova = map(Path, sys.argv[1:])
library(root, kova)
multi(root)
for key in ('library', 'multi'):
    archive_rows(root / key)
object_rows(root)
(root / 'empty-path').mkdir()
(root / 'refuse-path').mkdir()
script(root / 'refuse-path/ar', '''\
case "$2" in */lib*.a) printf 'partial\\n' > "$2";; esac
printf 'archive output\\n'
printf 'archive refusal\\n' >&2
exit 44
''')
