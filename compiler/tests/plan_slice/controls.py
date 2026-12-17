#!/usr/bin/env python3
"""Corrupt the lane frame of an image whose plan sweep refuses to complete.

Arguments: plan_slice, recording std-prefix.image, std source directory,
and a captured development image directory that still has unported plan rows.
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
program, prefix, std, source = map(Path, sys.argv[1:])
frames = bytearray((source / "graphs.rows").read_bytes())
assert frames[:4] == b"CGI3"
at = 4
while (size := struct.unpack_from("<I", frames, at)[0]):
    lane, ordinal, kind, part = struct.unpack_from("<IIII", frames, at + 4)
    if (lane, ordinal, kind) == (0, 0xFFFFFFFF, 2):
        assert part > 0
        frames[at + 20] ^= 1
        break
    at += 4 + size
else:
    raise SystemExit("missing lane 0 frame in control input")

with tempfile.TemporaryDirectory(prefix="plan-lane-") as scratch:
    changed = Path(scratch)
    for name in ("core-0.ksc", "graphs.tsv", "warm-0.ksw"):
        if (source / name).is_file():
            shutil.copyfile(source / name, changed / name)
    (changed / "graphs.rows").write_bytes(frames)
    run = subprocess.run(
        [program, "sweep", prefix, std, changed],
        env={**os.environ, "KOVA_SLICE_VERBOSE": "1"},
        capture_output=True,
        text=True,
    )
    if run.returncode == 0 or "lane:4294967295 DIFFERS" not in run.stdout or " SKIPPED: " not in run.stdout:
        raise SystemExit(run.stdout + run.stderr)
    print("plan_slice: tampered lane frame differs even with unported plan rows")
