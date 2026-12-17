#!/usr/bin/env python3
"""Negative controls for graph-only equality and required witnesses.

Run with the lower_slice binary and the arrays, c-narrow-args and cleanup
development capture directories (each ending in /one).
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
program, arrays, fallback, cleanup = map(Path, sys.argv[1:])


def base_frame(frames, ordinal):
    at = 4
    while (size := struct.unpack_from("<I", frames, at)[0]):
        if struct.unpack_from("<III", frames, at + 4) == (0, ordinal, 0):
            return at, size
        at += size + 4
    raise SystemExit(f"missing frame {ordinal} in control input")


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
at, size = base_frame(frames, ordinal)

with tempfile.TemporaryDirectory(prefix="lower-slice-") as scratch:
    changed = Path(scratch)
    shutil.copyfile(arrays / "core-0.ksc", changed / "core-0.ksc")
    (changed / "graphs.tsv").write_text("".join(line for line in tape if line != row))
    (changed / "graphs.rows").write_bytes(frames[:at] + frames[at + size + 4:])
    refused(changed, "projected")

    (changed / "graphs.tsv").write_text("".join(tape))
    graph = at + 20
    graph_end = graph + struct.unpack_from("<I", frames, at + 16)[0]
    has_result = struct.unpack_from("<I", frames, graph + 4)[0]
    returns_at = graph + 8 + 4 * has_result
    returns = struct.unpack_from("<I", frames, returns_at)[0]
    abi = returns_at + 4 + 4 * returns
    body = abi + 4 + struct.unpack_from("<I", frames, abi)[0]
    altered = bytearray(frames)
    # Change the first entry prototype lane (not the graph's actual input
    # lane) and one byte in the verifier-input table. Neither is compared.
    struct.pack_into("<I", altered, abi + 8, 0x4001)
    altered[graph_end - 1] ^= 1
    (changed / "graphs.rows").write_bytes(altered)
    run = subprocess.run([program, "receipt", "--require=projected", changed], capture_output=True, text=True)
    if run.returncode != 0:
        raise SystemExit(run.stdout + run.stderr)

    # The graph's sanitizer tag is a produced row, so changing it must fail.
    altered[body] ^= 1
    (changed / "graphs.rows").write_bytes(altered)
    out = refused(changed, "projected")
    if f"frame {ordinal} DIFFERS" not in out:
        raise SystemExit("changed graph row was not compared")

out = refused(fallback, "back_result")
if not re.search(r"[1-9][0-9]* fallback-admitted matches", out):
    raise SystemExit("control image must contain fallback-admitted matches")
# The cleanup runner produces its indirect call's ABI, unlike the entry ABI.
name = "core cleanup".encode().hex() + ":" + "run".encode().hex()
tape = (cleanup / "graphs.tsv").read_text()
(row,) = [line for line in tape.splitlines() if f"\t{name}\tpre-opt\t" in line]
ordinal = int(row.split("\t")[2])
frames = bytearray((cleanup / "graphs.rows").read_bytes())
at, _ = base_frame(frames, ordinal)
graph = at + 20
graph_end = graph + struct.unpack_from("<I", frames, at + 16)[0]
# Counted scalar prototype: parameters [ptr, ptr, word], result ptr.
shape = struct.pack("<12I", 44, 3, 2, 2, 0x4001, 1, 2, 0, 0, 0, 0, 0)
assert frames[graph:graph_end].count(shape) == 1
prototype = frames.index(shape, graph, graph_end)
struct.pack_into("<I", frames, prototype + 16, 0x2001)
with tempfile.TemporaryDirectory(prefix="lower-slice-") as temp:
    changed = Path(temp)
    shutil.copyfile(cleanup / "core-0.ksc", changed / "core-0.ksc")
    (changed / "graphs.tsv").write_text(tape)
    (changed / "graphs.rows").write_bytes(frames)
    result = subprocess.run([program, "receipt", changed], capture_output=True, text=True)
    if result.returncode == 0 or f"frame {ordinal} DIFFERS" not in result.stdout:
        raise SystemExit(result.stdout + result.stderr)

print("lower_slice: omitted inputs ignored; tampered graph/call ABI, deleted and fallback-only witnesses refused")
