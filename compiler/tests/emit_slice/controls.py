#!/usr/bin/env python3
"""Check ordered-constant replay: controls.py EMIT_SLICE POOLED_STRINGS_ONE."""

from pathlib import Path
import struct
import subprocess
import sys
import tempfile

program, capture = (Path(arg).resolve() for arg in sys.argv[1:])
paths = sorted(capture.glob("mir-0-*.ksm"), reverse=True)


def run(witnesses, error=None):
    result = subprocess.run(
        [program, "receipt", "--ordered-constants=2", *witnesses], capture_output=True, text=True
    )
    if error is None:
        ok = result.returncode == 0 and "2 ordered constants equal" in result.stdout
    else:
        ok = result.returncode != 0 and error in result.stderr
    if not ok:
        raise SystemExit(result.stdout + result.stderr)


run(paths)
# The fixture's final two fragments each have one read-only section aligned
# to one byte, one definition, and no fixups. Find their row boundaries.
raw = (capture / "fragments-0.kfr").read_bytes()
header = struct.pack("<III4BQ", 1, 1, 0, 1, 0, 0, 0, 0)
second = raw.rindex(header)
first = raw.rindex(header, 8, second)
for at in (first, second):
    size, = struct.unpack_from("<I", raw, at + len(header))
    following = at + len(header) + 4 + size
    assert size >= 1025 and raw[following - 1] == 0
    assert raw[following:].startswith(b"\x00\x01\x0d\x00\x00\x00core constant")

with tempfile.TemporaryDirectory(prefix="emit-slice-") as temp:
    scratch = Path(temp)
    for path in paths:
        (scratch / path.name).symlink_to(path)
    replay = [scratch / path.name for path in paths]
    kfr = scratch / "fragments-0.kfr"
    kfr.write_bytes(raw[:first] + raw[second:] + raw[first:second])
    run(replay, "ordered constant 0")
    count, = struct.unpack_from("<I", raw, 4)
    kfr.write_bytes(raw[:4] + struct.pack("<I", count - 1) + raw[8:second])
    run(replay, "recorded 1, emitted 2")

run(paths[1:], "missing witness for image row")
print("emit_slice: reversed argv passes; swapped and deleted constants and missing reuse witness refused")
