#!/usr/bin/env bash
# needs: python3
# links-macos: builds an empty program for macOS
set -euo pipefail
cd "$3"
echo 'fn main() {}' > empty.kova
"$1" build --target=macos-arm64 --out-dir=. empty.kova

# Even an empty program has the runtime's zero-fill pages. Check the mapping
# without needing a Mac or enough symbols in __LINKEDIT to corrupt the heap.
python3 - <<'PY'
from pathlib import Path
from struct import unpack_from

image = Path('empty').read_bytes()
segment = 0
at = 32  # mach_header_64
for _ in range(unpack_from('<I', image, 16)[0]):
    cmd, size = unpack_from('<II', image, at)
    if cmd == 0x19:  # LC_SEGMENT_64
        if image[at + 8:at + 15] == b'__DATA\0':
            data = segment
            vm_size, file_size = unpack_from('<Q8xQ', image, at + 32)
        segment += 1
    if cmd == 0x80000034:  # LC_DYLD_CHAINED_FIXUPS
        fixups = unpack_from('<I', image, at + 8)[0]
    at += size

assert vm_size > file_size, 'expected whole zero-fill pages in __DATA'
starts = fixups + unpack_from('<I', image, fixups + 4)[0]
offset = unpack_from('<I', image, starts + 4 + 4 * data)[0]
assert offset, 'expected chained pointers in __DATA'
page_size, count = unpack_from('<H14xH', image, starts + offset + 4)
assert 0 < count * page_size <= file_size, f'__DATA chains cover {count} pages, only {file_size // page_size} file-backed'
PY
