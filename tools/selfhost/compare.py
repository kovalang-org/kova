"""Compare ordered observations at a compiler boundary, without equating absent evidence."""

from dataclasses import dataclass
from itertools import zip_longest
from pathlib import Path
import re
import stat


@dataclass(frozen=True)
class Skip:
    reason: str


# result_hashes writes process time followed by the number of functions.
CPU_ROW = re.compile(rb'(?m)^cpu\t(0|[1-9][0-9]{0,19})\t(0|[1-9][0-9]*)\n')


def result_dump(data):
    def stable(row):
        if int(row[1]) >= 1 << 64:
            return row[0]
        return b'cpu\t0' + b"\t" + row[2] + b"\n"
    return CPU_ROW.sub(stable, data)


def difference(a, b, archive_windows=None, *, key=None):
    """First changed row (or byte window for a file), bounded even for a large artifact."""
    if isinstance(a, Path) and isinstance(b, Path):
        mode_a, mode_b = (stat.S_IMODE(p.stat().st_mode) for p in (a, b))
        if mode_a != mode_b:
            return f'mode\n- {mode_a:04o}\n+ {mode_b:04o}'
        if key == 'workspace/.result-hashes':
            x, y = (result_dump(p.read_bytes()) for p in (a, b))
            return byte_difference(x, y, 0) if x != y else None
        if archive_windows and a.suffix == b.suffix == '.a':
            left, right = a.read_bytes(), b.read_bytes()
            if left == right:
                return None
            x, y = (archive_bytes(data, window) for data, window in zip((left, right), archive_windows))
            if x is not None and y is not None:
                return byte_difference(x, y, 0) if x != y else None
        with a.open('rb') as left, b.open('rb') as right:
            offset = 0
            while True:
                x, y = left.read(65536), right.read(65536)
                if x != y:
                    return byte_difference(x, y, offset)
                if not x:
                    return None
                offset += len(x)
    if a == b:
        return None
    if isinstance(a, bytes) and isinstance(b, bytes):
        for i, (x, y) in enumerate(zip_longest(a.splitlines(keepends=True), b.splitlines(keepends=True)), 1):
            if x != y:
                return f'row {i}\n- {repr(x)[:480]}\n+ {repr(y)[:480]}'
    return f'- {a!r}\n+ {b!r}'


def byte_difference(a, b, offset):
    i = next(i for i, (u, v) in enumerate(zip_longest(a, b)) if u != v)
    return f'byte {offset + i}\n- {a[i:i+40]!r}\n+ {b[i:i+40]!r}'


def archive_bytes(data, window):
    """Exclude only ar member timestamps within the observation's wall-clock window.

    Some system archivers use build time even with a fixed source epoch.
    Keep member order, names, uid/gid/mode, sizes, padding and payloads exact.
    """
    if not data.startswith(b'!<arch>\n'):
        return None
    out = bytearray(data)
    pos = 8
    while pos < len(data):
        header = data[pos:pos + 60]
        size = header[48:58].strip(b' ')
        if len(header) != 60 or header[58:] != b'`\n' or not size.isdigit():
            return None
        stamp = header[16:28].strip(b' ')
        if stamp and not stamp.isdigit():
            return None
        if stamp and window[0] <= int(stamp) <= window[1]:
            out[pos + 16:pos + 28] = b'<wall-time> '
        length = int(size)
        pos += 60 + length + (length % 2)
    return out if pos == len(data) else None


MISSING = object()


def first_difference(left, right, archive_windows=None):
    for key in dict.fromkeys((*left, *right)):
        a, b = left.get(key, MISSING), right.get(key, MISSING)
        if a is MISSING or b is MISSING:
            delta = 'row missing on left' if a is MISSING else 'row missing on right'
        else:
            delta = difference(a, b, archive_windows, key=key)
        if delta:
            return key, delta
    return '', ''


def has_fragments(rows):
    return any(value for key, value in rows.items() if key.rsplit(' ', 1)[-1] in ('frag', 'frag-order'))


class Report:
    def __init__(self, boundary, archive_windows=None):
        self.boundary = boundary
        self.archive_windows = archive_windows
        self.compared = self.changed = self.unmatched = self.skipped = 0

    def compare(self, name, left, right):
        if not left or not right or isinstance(left, Skip) != isinstance(right, Skip):
            self.unmatched += 1
            print(f'UNMATCHED {self.boundary}: {name}: '
                  f'{"present" if left and isinstance(left, dict) else left} / '
                  f'{"present" if right and isinstance(right, dict) else right}')
        elif isinstance(left, Skip) and left == right:
            self.skipped += 1
            print(f'SKIP {self.boundary}: {name}: {left.reason}')
        else:
            self.compared += 1
            if isinstance(left, Skip):
                left, right = {'skip reason': left.reason}, {'skip reason': right.reason}
            key, delta = first_difference(left, right, self.archive_windows)
            if delta:
                print(f'DIFF {self.boundary}: {name}: {key}: {delta}')
                self.changed += 1

    def emission(self, name, left, right):
        # An empty payload is a skip only if the observed action receipts agree.
        if left and isinstance(left, dict) and left == right and not has_fragments(left):
            left = right = Skip('no emitted fragments')
        self.compare(name, left, right)

    def finish(self):
        print(f'{self.boundary}: {self.compared} compared, {self.changed} different, '
              f'{self.unmatched} unmatched, {self.skipped} skipped')
        return self.changed == self.unmatched == 0 and self.compared > 0


ASAN_FAULT = rb'heap-(?:buffer-overflow|use-after-free)'
ASAN_HEADER = re.compile(rb'(?m)^={20,}\n==(\d+)==ERROR: AddressSanitizer: (' + ASAN_FAULT + rb') '
                         rb'on address 0x[0-9a-f]+ at pc 0x[0-9a-f]+ bp 0x[0-9a-f]+ sp 0x[0-9a-f]+\n')
ASAN_ADDRESSES = re.compile(rb'(?m)^(?P<shadow>  |=>)0x[0-9a-f]+(?=: )'
                            rb'|(?<= at )0x[0-9a-f]+(?= thread T\d+$)'
                            rb'|^0x[0-9a-f]+(?= is located )'
                            rb'|(?<= region \[)0x[0-9a-f]+,0x[0-9a-f]+(?=\))'
                            rb'|^(?P<frame>    #\d+ )0x[0-9a-f]+(?= +\()')
ASAN_PRODUCT = re.compile(rb'(?m)^(    #\d+ .*?\(|SUMMARY: AddressSanitizer: ' + ASAN_FAULT + rb' \()'
                          rb'([^\n]*?/)kova-(?:[0-9a-f]{16}/products|run-[0-9a-f]{16})(?=/)')


def asan_report(data, faults):
    """Normalise only process-specific fields in a fixture's expected report.

    Preserve the stack shape, image offsets, build IDs, access size, shadow
    bytes and everything outside the report. An unknown format compares raw.
    """
    if (match := ASAN_HEADER.search(data)) and match[2] in faults:
        end = b'\n==' + match[1] + b'==ABORTING\n'
        stop = data.find(end, match.end() - 1)
        if stop != -1:
            header = match[0].replace(b'==' + match[1] + b'==ERROR', b'==<pid>==ERROR')
            # Don't rewrite the separator and its newline, only the address fields.
            header = re.sub(rb'0x[0-9a-f]+', b'<addr>', header)
            report = ASAN_ADDRESSES.sub(lambda m: (m['frame'] or m['shadow'] or b'') + b'<addr>',
                                        data[match.end():stop + 1])
            report = ASAN_PRODUCT.sub(rb'\1\2kova-<temp>/products', report)
            return data[:match.start()] + header + report + b'==<pid>==ABORTING\n' + data[stop + len(end):]
    return data


HEX = re.compile(rb'[0-9a-f]{16}')


def fragments(data):
    """Compare payloads and emission order independently, without cache keys."""
    payloads, order = [], {}
    for line in data.split(b'\n'):
        cols = line.split(b'\t')
        if cols[0] == b'frag':
            if len(cols) != 9 or not all(HEX.fullmatch(h) for h in cols[4:]):
                raise ValueError(f'malformed frag row: {line!r}')
            payloads.append(b'\t'.join(cols[:3] + cols[4:]) + b'\n')
        elif cols[0] == b'frag-order':
            if (len(cols) != 5 or not cols[1].isdigit() or not int(cols[1]) or not cols[2]
                    or not cols[3].isdigit() or not HEX.fullmatch(cols[4])):
                raise ValueError(f'malformed frag-order row: {line!r}')
            slot = (int(cols[1]), int(cols[3]))
            if slot in order:
                raise ValueError(f'duplicate emission slot: {line!r}')
            order[slot] = line + b'\n'
    # The producer sorts text. Regroup order rows by numeric image and slot;
    # keep the form and hash at each slot, including for unnamed helpers.
    slots = sorted(order)
    for i, (image, ordinal) in enumerate(slots):
        if ordinal != (slots[i - 1][1] + 1 if i and slots[i - 1][0] == image else 0):
            raise ValueError(f'missing emission slot before image {image}, ordinal {ordinal}')
    return {'frag': b''.join(sorted(payloads)),
            'frag-order': b''.join(order[slot] for slot in slots)}


# Additional boundaries supply ordered mappings of row names to bytes, or an explicit Skip.
# They own their row schema; the comparison/reporting layer does not need to change.
ROW_READERS = {'emission': fragments}
