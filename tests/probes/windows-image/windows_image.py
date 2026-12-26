"""Reads the executables kova's own linker writes for Windows beside lld-link's of the same inputs.

No Windows is needed: nothing runs. The programs are the Windows lane's (tools/windows_lane.py). What is checked: that every part of each file is
where its headers say, by the rules of Windows' loader; and that the two linkers agree on what isn't theirs to choose:
the headers, the imports, thread-local storage and its callbacks, each kept function with its unwind description, and
how many addresses move with the image. llvm-readobj, where it is installed, must read the same and complain of nothing.
"""

from collections import Counter
import os
from pathlib import Path
import re
import shutil
import struct
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[3] / 'tools'))
import windows_lane

PAGE, FILE = 4096, 512
IMPORTS, EXCEPTIONS, RELOCATIONS, TLS, SLOTS = 1, 3, 5, 9, 12
CODE, WRITABLE = 0x2000_0000, 0x8000_0000


class Image:
    """An executable, its parts read by the format's rules; every address is from the image's start."""

    def __init__(self, data):
        self.data = data
        assert data[:2] == b'MZ'
        pe, = struct.unpack_from('<I', data, 0x3c)
        assert data[pe:pe + 4] == b'PE\0\0'
        self.machine, count, self.time, symbols, _, optional, self.flags = struct.unpack_from('<HHIIIHH', data, pe + 4)
        at = pe + 24
        assert struct.unpack_from('<H', data, at) == (0x20b,) and optional == 112 + 8 * 16 and symbols == 0
        self.entry, _, self.base, page, file = struct.unpack_from('<IIQII', data, at + 16)
        assert (page, file) == (PAGE, FILE) and self.base % 65536 == 0
        self.system = struct.unpack_from('<HH', data, at + 48)
        self.size, headers, _, self.subsystem, self.loading = struct.unpack_from('<IIIHH', data, at + 56)
        self.directories = [struct.unpack_from('<II', data, at + 112 + 8 * k) for k in range(16)]
        first = at + optional
        assert first + 40 * count <= headers and headers % FILE == 0
        assert not any(data[first + 40 * count:headers]), 'something between the headers and the first section'
        self.sections, address, start = [], PAGE, headers
        for k in range(count):
            row = first + 40 * k
            size, where, raw, file, *none, flags = struct.unpack_from('<6I2HI', data, row + 8)
            assert (where, none) == (address, [0, 0, 0, 0]) and size, 'sections follow each other in memory'
            assert file == (start if raw else 0) and raw % FILE == 0, 'and in the file'
            assert flags & (CODE | WRITABLE) != CODE | WRITABLE, 'code that can be written'
            self.sections.append((data[row:row + 8].rstrip(b'\0').decode(), where, size, raw, file, flags))
            address, start = where + (size + PAGE - 1) // PAGE * PAGE, start + raw
        assert self.size == address and len(data) == start
        assert self.section(self.entry)[5] & CODE
        self.relocations = self.read_relocations()
        self.imports = self.read_imports()
        self.unwind = self.read_unwind()
        self.tls = self.read_tls()

    def section(self, address):
        return next(s for s in self.sections if s[1] <= address < s[1] + s[2])

    def read(self, form, address):
        size = struct.calcsize('<' + form)
        _, where, size_in_memory, raw, file, _ = self.section(address)
        at = address - where
        assert at + size <= size_in_memory
        return struct.unpack('<' + form, self.data[file:file + raw][at:at + size].ljust(size, b'\0'))

    def text(self, address):
        out = b''
        while byte := self.read('B', address + len(out))[0]:
            out += bytes([byte])
        return out.decode()

    def read_relocations(self):
        """Where each address is that the loader moves."""
        at, size = self.directories[RELOCATIONS]
        end, found = at + size, []
        while at < end:
            page, block = self.read('II', at)
            assert page % PAGE == 0 and block % 4 == 0 and block >= 8
            for word in self.read(f'{(block - 8) // 2}H', at + 8):
                assert word >> 12 in (0, 10)
                if word >> 12:
                    found.append(page | word & 0xfff)
            at += block
        assert at == end and found == sorted(set(found))
        for place in found:
            self.section(self.read('Q', place)[0] - self.base)
        return set(found)

    def pointer(self, address):
        """The address in the image that is at `address`, which must move with it; None for a null, which mustn't."""
        value, = self.read('Q', address)
        assert (value != 0) == (address in self.relocations), hex(address)
        return value - self.base if value else None

    def read_imports(self):
        """The names of each DLL, by the table whose slots the loader fills."""
        at, size = self.directories[IMPORTS]
        slots, slots_size = self.directories[SLOTS]
        out, filled = {}, set()
        assert size % 20 == 0 and not any(self.read('5I', at + size - 20))
        for row in range(at, at + size - 20, 20):
            lookup, time, forward, name, slot = self.read('5I', row)
            assert (time, forward) == (0, 0) and self.text(name).lower() not in out
            names = []
            while entry := self.read('Q', lookup + 8 * len(names))[0]:
                assert entry >> 31 == 0 and entry % 2 == 0
                assert self.read('Q', slot + 8 * len(names)) == (entry,)
                filled.add(slot + 8 * len(names))
                names.append(self.text(entry + 2))
            assert self.read('Q', slot + 8 * len(names)) == (0,)
            out[self.text(name).lower()] = sorted(names)
        assert all(slots <= s < slots + slots_size for s in filled)
        self.slots = filled
        return out

    def read_unwind(self):
        """Each row of the unwind table: where its code starts and ends, and its description's bytes."""
        at, size = self.directories[EXCEPTIONS]
        rows = [self.read('III', at + 12 * k) for k in range(size // 12)]
        assert size % 12 == 0 and all(a[1] <= b[0] for a, b in zip(rows, rows[1:])), 'unsorted, or one over another'
        out = []
        for start, end, info in rows:
            assert start < end and info % 4 == 0 and self.section(start)[5] & CODE and self.section(end - 1)[5] & CODE
            head, prologue, codes, _ = self.read('4B', info)
            assert head & 7 == 1 and prologue <= end - start
            length = 4 + 2 * (codes + codes % 2)
            if head >> 3 == 4:  # chained: the row whose frame this one continues
                assert self.read('III', info + length) in rows
            out.append((start, end, bytes(self.read(f'{length}B', info))))
        return out

    def read_tls(self):
        """The template's bytes, its alignment and how many callbacks there are."""
        at, size = self.directories[TLS]
        if not size:
            return None
        assert size == 40
        start, end, index, callbacks = (self.pointer(at + 8 * k) for k in range(4))
        assert self.section(index)[5] & WRITABLE and self.read('I', index) == (0,)
        zeros, flags = self.read('II', at + 32)
        functions = []
        while function := self.pointer(callbacks + 8 * len(functions)):
            assert self.section(function)[5] & CODE
            functions.append(function)
        return bytes(self.read(f'{end - start}B', start)) + bytes(zeros), 1 << (flags >> 20) - 1, functions


def readobj(tool, path, image):
    """llvm-readobj complains of nothing in the file `path`, and reads as many of each part as `image` has."""
    ran = subprocess.run([tool, '--file-headers', '--sections', '--coff-imports', '--coff-tls-directory',
                          '--coff-basereloc', '--unwind', path], capture_output=True, text=True)
    assert ran.returncode == 0 and not ran.stderr and 'warning' not in ran.stdout, ran.stderr[:2000]

    def values(key):
        return re.findall(rf'^ *{key}: (.*?)$', ran.stdout, re.M)

    assert values('TimeDateStamp') == ['1970-01-01 00:00:00 (0x0)']
    assert values('Type').count('DIR64') == len(image.relocations)
    assert [int(re.search(r'0x\w+', v)[0], 16) for v in values('StartAddress')] == [image.base + r[0] for r in image.unwind]
    assert sorted(v.split(' (')[0] for v in values('Symbol')) == sorted(n for names in image.imports.values() for n in names)


def compare(own, lld):
    """The two images of the same inputs agree on what the inputs decide."""
    for part in ('machine', 'flags', 'base', 'system', 'subsystem', 'loading', 'imports'):
        assert getattr(own, part) == getattr(lld, part), (part, getattr(own, part), getattr(lld, part))
    kept, wanted = (Counter((end - start, info) for start, end, info in i.unwind) for i in (own, lld))
    assert kept == wanted, 'other functions, or other descriptions of them'
    assert bool(own.tls) == bool(lld.tls)
    extra = 0
    if own.tls:
        (template, alignment, callbacks), (*_, theirs) = own.tls, lld.tls
        assert (alignment, len(callbacks)) == (lld.tls[1], len(theirs))
        # Each linker has the variables in an order of its own, so the gaps before aligned ones differ.
        assert abs(len(template) - len(lld.tls[0])) <= alignment
        # What an object names for the linker to keep (`/INCLUDE:`), here the directory and the two callbacks, kova's
        # linker keeps through a table of pointers.
        extra = 1 + len(callbacks)
    assert len(own.relocations) == len(lld.relocations) + extra


def check(programs, tool):
    """Every program of the folder `programs` that is linked by both."""
    for path in sorted(programs.glob('*_own.exe')):
        own = Image(path.read_bytes())
        assert own.time == 0
        compare(own, Image((programs / path.name.replace('_own', '_lld')).read_bytes()))
        if tool:
            readobj(tool, path, own)
        print(f'{path.stem}: {len(own.data)} bytes, {sum(map(len, own.imports.values()))} imports, {len(own.unwind)} '
              f'frames, {len(own.relocations)} addresses that move')
        yield path


def main(kova, work):
    os.environ['KOVA'] = kova
    (work / 'programs').mkdir()
    (work / 'scratch').mkdir()
    windows_lane.link_pairs(work / 'programs', work / 'scratch')
    tool = shutil.which('llvm-readobj') or shutil.which('llvm-readobj-18')
    assert tool or not os.environ.get('GITHUB_ACTIONS'), 'llvm-readobj is missing'
    if not tool:
        print('no llvm-readobj: the files are read by this probe alone')
    checked = list(check(work / 'programs', tool))
    linked = {program for program, _, _ in windows_lane.RUNS.values() if program.endswith('_own')}
    assert linked and {path.stem for path in checked} == linked, (checked, linked)
    for path in checked:
        data = path.read_bytes()
        assert str(work).encode() not in data and str(windows_lane.TOOLS.parent).encode() not in data, 'a path'
    print('windows-image: ok')


if __name__ == '__main__':
    main(sys.argv[1], Path(sys.argv[2]).resolve())
