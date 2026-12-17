#!/usr/bin/env python3
"""Corrupt one compared frame and require a difference at that row.

Arguments: [--reader] plan_slice, recording std-prefix.image, std source
directory, and a captured development image directory. Use --reader with
reader_buffer.kova; otherwise use an image with unported plan rows.
"""

from pathlib import Path
import os
import resource
import shutil
import struct
import subprocess
import sys
import tempfile


resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
reader = sys.argv[1:2] == ["--reader"]
program, prefix, std, source = map(Path, sys.argv[2 if reader else 1:])
mode, row_kind, ordinal = "sweep", "lane", 0xFFFFFFFF
if reader:
    mode, row_kind = "receipt", "binding"
    [ordinal] = [
        int(fields[2])
        for line in (source / "graphs.tsv").read_text().splitlines()
        if (fields := line.split("\t"))[:2] == [row_kind, "0"]
        and '"FA0:MA0:10:ByteReader4:read"' in fields[3]
    ]
frames = bytearray((source / "graphs.rows").read_bytes())
assert frames[:4] == b"CGI3"
at = 4
while (size := struct.unpack_from("<I", frames, at)[0]):
    lane, frame_ordinal, kind, part = struct.unpack_from("<IIII", frames, at + 4)
    if (lane, frame_ordinal, kind) == (0, ordinal, 2):
        assert part > 0
        frames[at + 20] ^= 1
        break
    at += 4 + size
else:
    raise SystemExit(f"missing {row_kind}:{ordinal} frame in control input")

with tempfile.TemporaryDirectory(prefix="plan-control-") as scratch:
    changed = Path(scratch)
    for name in ("core-0.ksc", "graphs.tsv", "warm-0.ksw"):
        if (source / name).is_file():
            shutil.copyfile(source / name, changed / name)
    (changed / "graphs.rows").write_bytes(frames)
    run = subprocess.run(
        [program, mode, prefix, std, changed],
        env={**os.environ, "KOVA_SLICE_VERBOSE": "1"},
        capture_output=True,
        text=True,
    )
    if (
        run.returncode == 0
        or f"{row_kind}:{ordinal} DIFFERS" not in run.stdout
        or (not reader and " SKIPPED: " not in run.stdout)
    ):
        raise SystemExit(run.stdout + run.stderr)
    print(f"plan_slice: tampered {row_kind}:{ordinal} rejected by {mode}")
