#!/usr/bin/env python3
"""Negative controls: a deleted witness and a matching fallback-only witness.

Run with the lower_slice binary, the arrays development capture directory
and the c-narrow-args development capture directory (each ending in /one).
"""

from pathlib import Path
import re
import resource
import shutil
import struct
import subprocess
import sys
import tempfile


resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
program, arrays, fallback = map(Path, sys.argv[1:])


def refused(capture, witness):
    run = subprocess.run([program, "receipt", f"--require={witness}", capture], capture_output=True, text=True)
    if run.returncode == 0 or f"required witness {witness} matched 0 times" not in run.stdout:
        raise SystemExit(run.stdout + run.stderr)
    return run.stdout


source = Path(__file__).with_name("input") / "arrays.kova"
start = source.read_bytes().index(b"fn projected(")
tape = (arrays / "graphs.tsv").read_text().splitlines(keepends=True)
(row,) = [line for line in tape if line.startswith("graph\t0\t") and "\tbase\tpre-opt\t" in line
          and line.split("\t")[5] == str(start)]
ordinal = int(row.split("\t")[2])
frames = (arrays / "graphs.rows").read_bytes()
at = 4
while (size := struct.unpack_from("<I", frames, at)[0]):
    if struct.unpack_from("<III", frames, at + 4) == (0, ordinal, 0):
        break
    at += size + 4
if not size:
    raise SystemExit("missing projected frame in control input")

with tempfile.TemporaryDirectory(prefix="lower-slice-") as scratch:
    changed = Path(scratch)
    shutil.copyfile(arrays / "core-0.ksc", changed / "core-0.ksc")
    (changed / "graphs.tsv").write_text("".join(line for line in tape if line != row))
    (changed / "graphs.rows").write_bytes(frames[:at] + frames[at + size + 4:])
    refused(changed, "projected")

out = refused(fallback, "back_result")
if not re.search(r"[1-9][0-9]* fallback-admitted matches", out):
    raise SystemExit("control image must contain fallback-admitted matches")
print("lower_slice: deleted and fallback-only witnesses both refused")
