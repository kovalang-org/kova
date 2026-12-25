"""Links the objects kova writes for Windows with lld-link and reads the executables back.

No Windows is needed: nothing runs. The runtime for Windows doesn't exist yet, so each name an object imports is
defined here as a function that traps. What is checked: the same bytes each time; every section and symbol as
llvm-readobj reads them, where it is installed; every relocated field in the executable; that the PC table's bounds
hold its rows and nothing else; that the unwind table is that of the kept code, in order; and that a function nothing
uses is dropped with its rows.
"""

import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys

CASE = Path(__file__).resolve().parents[2] / 'cases/tooling/compile_only_target'
ADDR64, IMAGE32, REL32 = 1, 3, 4
FRAME = bytes.fromhex('554889e5')  # push rbp; mov rbp, rsp
EXPORTED = '''import std
import std::stdout

pub export c fn doubled(n: i64) i64 {
    return n * 2
}

fn main(io: std::Io) !std::IoError {
    try stdout::print("${doubled(21)}\\n", io)
}
'''
ENTRY = '''
extern const char __start_kova_pc[], __stop_kova_pc[];
int ROOT(void);
extern const void *const found[];
const void *const found[] = {__start_kova_pc, __stop_kova_pc, (void *)ROOT};
const void *entry(int k) { return found[k]; }
'''


class Object:
    """An object in the extended format: its sections and symbols, by number and by index."""

    def __init__(self, data):
        self.data = data
        zero, ones, version, machine, time = struct.unpack_from('<HHHHI', data)
        assert (zero, ones, version, machine, time) == (0, 0xffff, 2, 0x8664, 0)
        count, symbols, symbol_count = struct.unpack_from('<III', data, 44)
        strings = symbols + 20 * symbol_count
        assert strings + struct.unpack_from('<I', data, strings)[0] == len(data)

        def text(at):
            return data[at:data.index(b'\0', at)].decode()

        self.symbols = {}  # name, section, value, whether external
        self.unwind = {}  # by section of code, that of its unwind rows
        index = 0
        while index < symbol_count:
            at = symbols + 20 * index
            zero, long = struct.unpack_from('<II', data, at)
            name = text(strings + long) if not zero else data[at:at + 8].rstrip(b'\0').decode()
            value, section, _, storage, extra = struct.unpack_from('<IIHBB', data, at + 8)
            self.symbols[index] = (name, section, value, storage == 2)
            if name == '.pdata' and extra:
                low, high = struct.unpack_from('<HxxH', data, at + 32)
                self.unwind[high << 16 | low] = section
            index += 1 + extra
        self.sections = {}  # name, bytes, relocations
        for k in range(count):
            at = 56 + 40 * k
            size, raw, rows, _, relocations, _, flags = struct.unpack_from('<IIIIHHI', data, at + 16)
            assert flags & 0x1000, 'a section a linker must keep'
            self.sections[k + 1] = (data[at:at + 8].rstrip(b'\0').decode(), data[raw:raw + size] if raw else b'',
                                    [struct.unpack_from('<IIH', data, rows + 10 * r) for r in range(relocations)])

    def imports(self):
        return [name for name, section, _, _ in self.symbols.values() if section == 0]


class Linked:
    """An executable of `obj` that keeps what `root` uses, and where its symbols are."""

    def __init__(self, obj, root, work):
        self.obj = obj
        work.mkdir()
        (work / 'kova.obj').write_bytes(obj.data)
        (work / 'entry.c').write_text(ENTRY.replace('ROOT', root))
        (work / 'runtime.s').write_text('.text\n' + ''.join(f'.globl "{n}"\n"{n}": int3\n' for n in obj.imports()))
        for source in ('entry.c', 'runtime.s'):
            subprocess.run(['clang', '--no-default-config', '--target=x86_64-pc-windows-msvc', '-c', source],
                           cwd=work, check=True)
        subprocess.run(['lld-link', '/nologo', '/nodefaultlib', '/subsystem:console', '/entry:entry', '/opt:ref,noicf',
                        '/map:program.map', '/out:program.exe', 'kova.obj', 'entry.o', 'runtime.o'], cwd=work, check=True)
        self.data = (work / 'program.exe').read_bytes()
        rows = re.findall(r'^ [0-9a-f]{4}:[0-9a-f]{8} +(.+?) +([0-9a-f]{16}) .*?(\S+)$',
                          (work / 'program.map').read_text(), re.M)
        self.names = {}
        for name, address, source in rows:
            if source.endswith('kova.obj'):
                assert name not in self.names, f'{name} twice'
            if source.endswith('kova.obj') or name not in self.names:
                self.names[name] = int(address, 16)
        pe, = struct.unpack_from('<I', self.data, 0x3c)
        count, = struct.unpack_from('<H', self.data, pe + 6)
        optional, = struct.unpack_from('<H', self.data, pe + 20)
        base, = struct.unpack_from('<Q', self.data, pe + 24 + 24)
        self.base, self.table = base, struct.unpack_from('<II', self.data, pe + 24 + 112 + 24)
        self.sections = {}
        for k in range(count):
            at = pe + 24 + optional + 40 * k
            size, address, raw, start = struct.unpack_from('<IIII', self.data, at + 8)
            self.sections[self.data[at:at + 8].rstrip(b'\0').decode()] = (base + address, size, raw, start)
        # Where each kept section of the object is, by a symbol of it.
        self.placed = {section: self.names[name] - value for name, section, value, _ in obj.symbols.values()
                       if section and name in self.names and name != obj.sections[section][0]}

    def at(self, address):
        return next(start + address - first for first, _, raw, start in self.sections.values()
                    if first <= address < first + raw)

    def read(self, form, address):
        return struct.unpack_from('<' + form, self.data, self.at(address))

    def text(self, address):
        at = self.at(address)
        return self.data[at:self.data.index(b'\0', at)].decode()

    def check_fields(self):
        """Every kept section's bytes are the object's, but for its relocated fields, which hold what they should."""
        fields = 0
        for number, base in self.placed.items():
            name, want, relocations = self.obj.sections[number]
            if not want:
                continue
            got = bytearray(self.data[self.at(base):self.at(base) + len(want)])
            for offset, symbol, kind in relocations:
                named, section, value, _ = self.obj.symbols[symbol]
                target = self.placed[section] + value if section else self.names[named]
                form = {ADDR64: 'q', IMAGE32: 'I', REL32: 'i'}[kind]
                addend, = struct.unpack_from('<' + form, want, offset)
                field, = struct.unpack_from('<' + form, got, offset)
                place = {ADDR64: 0, IMAGE32: self.base, REL32: base + offset + 4}[kind]
                assert field == target + addend - place, (name, hex(offset), named)
                struct.pack_into('<' + form, got, offset, addend)
                fields += 1
            assert got == want, (name, number)
        return fields

    def check_unwind(self):
        """The unwind table has the rows of each kept section of code, in order, and those of the C entry."""
        want = []
        for code, base in self.placed.items():
            name, body, _ = self.obj.sections[code]
            if not name.startswith('.text'):
                continue
            rows, relocations = self.obj.sections[self.obj.unwind[code]][1:] if code in self.obj.unwind else (b'', [])
            found = list(struct.iter_unpack('<III', rows))
            assert body.startswith(FRAME) == ((0, len(body)) in [row[:2] for row in found]), code
            assert [(at, kind) for at, _, kind in relocations] == [(4 * k, IMAGE32) for k in range(3 * len(found))]
            for k, (start, end, info) in enumerate(found):
                symbols = [self.obj.symbols[symbol] for _, symbol, _ in relocations[3 * k:3 * k + 3]]
                assert [symbol[1] for symbol in symbols[:2]] == [code, code]
                assert body[start:].startswith(FRAME) and end <= len(body)
                info += self.placed[symbols[2][1]]
                want.append((base + start - self.base, base + end - self.base, info - self.base))
        at, size = self.table
        got = [self.read('III', self.base + row) for row in range(at, at + size, 12)]
        assert all(a[1] <= b[0] for a, b in zip(got, got[1:])), got
        assert set(want) <= set(got) and len(got) - len(want) <= 1, (want, got)
        return len(want)

    def rows(self):
        """The names of the PC table's rows, each checked against the function it covers."""
        start, stop, _ = self.read('QQQ', self.names['found'])
        table, size, _, _ = self.sections['kovapc']
        # A zeroed row before the table and one after, and nothing but rows between.
        assert (start, stop) == (table + 16, table + size - 16), (start, stop, table, size)
        assert (stop - start) % 16 == 0
        functions = {address: name for name, address in self.names.items()}
        named = {}
        for row in range(start, stop, 16):
            code, length, info, _ = self.read('iIiI', row)
            assert code and length, 'a row of no function'
            section = next(k for k, base in self.placed.items() if base == row + code and self.obj.sections[k][0] == '.text')
            assert len(self.obj.sections[section][1]) == length
            shown = None
            if info:
                name, = self.read('i', row + 8 + info)
                shown = self.text(row + 8 + info + name) if name else None
            named[functions[row + code]] = shown
        assert len(named) == (stop - start) // 16
        return named


def build(kova, source, out, *flags):
    out.mkdir()
    env = dict(os.environ, KOVA_INTERNAL_OBJECT=str(out / 'made.obj'))
    subprocess.run([kova, 'build', '--target=windows-x86_64', f'--out-dir={out}', *flags, source], cwd=out, env=env, check=True)
    assert [p.name for p in out.iterdir()] == ['made.obj'], 'more than the object was written'
    return (out / 'made.obj').read_bytes()


def readobj(tool, data, work):
    """What llvm-readobj makes of the object, against what this file's reader does."""
    path = work / 'read.obj'
    path.write_bytes(data)
    shown = subprocess.run([tool, '--file-header', '--sections', '--symbols', '--relocations', path], check=True,
                           capture_output=True, text=True)
    assert not shown.stderr, shown.stderr
    obj = Object(data)
    header, sections = shown.stdout.partition('Sections [')[::2]
    assert 'IMAGE_FILE_MACHINE_AMD64' in header and f'SectionCount: {len(obj.sections)}\n' in header, header
    sections, relocations = sections.partition('\nRelocations [')[::2]
    relocations, symbols = relocations.partition('\nSymbols [')[::2]
    names = re.findall(r'^    Name: (\S+) \(', sections, re.M)
    assert names == [name for name, _, _ in obj.sections.values()]
    rows = re.findall(r'^    0x([0-9A-F]+) IMAGE_REL_AMD64_(\w+) (.+) \((\d+)\)$', relocations, re.M)
    assert [(int(at, 16), {'ADDR64': ADDR64, 'ADDR32NB': IMAGE32, 'REL32': REL32}[kind], int(index)) for at, kind, _, index in rows] == [
        (at, kind, symbol) for _, _, found in obj.sections.values() for at, symbol, kind in found]
    kept = re.findall(r'^      Selection: (\w+)', symbols, re.M)
    with_code = [k for k, (name, _, _) in obj.sections.items() if name in ('kovapc$m', '.pdata')]
    assert kept.count('Associative') == len(with_code) and kept.count('Any') == 2, kept
    assert len(kept) == len(obj.sections)
    # Each row's section goes with a section of code. No body here has a cold part.
    parents = re.findall(r'Selection: Associative \(0x5\)\n +AssocSection: (\S+) \((\d+)\)', symbols)
    assert len(parents) == len(with_code) and all(obj.sections[int(k)][0] == '.text' for _, k in parents), parents


def main(kova, work):
    tool = shutil.which('llvm-readobj') or shutil.which('llvm-readobj-18')
    if not tool:
        print('not run: the object as llvm-readobj reads it (no llvm-readobj)')
    for tier, flags in (('development', ()), ('release', ('--release',))):
        here = work / tier
        here.mkdir()
        exported = here / 'exported.kova'
        exported.write_text(EXPORTED)
        # The first is linked with C, so its code would load C's addresses from a table; pure Kova's holds them itself.
        for program, source in (('calls', CASE), ('pure', CASE / 'pure/pure.kova'), ('exported', exported)):
            data = build(kova, source, here / f'{program}-first', *flags)
            assert build(kova, source, here / f'{program}-second', *flags) == data, 'another build, other bytes'
            assert str(work).encode() not in data and str(CASE.parent).encode() not in data, 'a path'
            if tool:
                readobj(tool, data, here)
            obj = Object(data)
            # The C runtime's own.
            assert 'memmove' in obj.imports(), obj.imports()
            linked = Linked(obj, 'main', here / f'{program}-main')
            fields, unwind, rows = linked.check_fields(), linked.check_unwind(), linked.rows()
            print(f'{tier} {program}: {len(obj.sections)} sections, {fields} fields, {unwind} frames, {len(rows)} rows')
            assert fields and unwind and bool(rows) == (tier == 'development')
            if program == 'calls' and rows:
                assert rows['calls::total'] == 'total', rows
            if program == 'exported':
                alone = Linked(obj, 'doubled', here / 'doubled')
                alone.check_fields()
                assert alone.check_unwind() < unwind
                assert 'main' in linked.names and 'main' not in alone.names, alone.names
                assert set(alone.rows()) == ({'app::doubled'} if rows else set()), alone.names
    print('windows-object: ok')


if __name__ == '__main__':
    main(sys.argv[1], Path(sys.argv[2]).resolve())
