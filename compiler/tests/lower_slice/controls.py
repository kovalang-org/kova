#!/usr/bin/env python3
"""Negative controls for graph-only equality and required witnesses.

Run with the lower_slice binary and the arrays, c-narrow-args and cleanup
development capture directories (each ending in /one). To run the paired
row deletion control on another fixture:

    controls.py LOWER_SLICE --delete-witness SOURCE NAME CAPTURE [CAPTURE ...]

For a generated witness, pass `SCOPE/NAME` as NAME. SOURCE is not read.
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
program = Path(sys.argv[1])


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


def witness_row(tape, source, witness):
    rows = [(line, line.split("\t")) for line in tape.splitlines(keepends=True)
            if line.startswith("graph\t0\t")]
    if "/" in witness:
        generated = ":".join(part.encode().hex() for part in witness.split("/", 1))
        (row,) = [line for line, cols in rows if cols[9:11] == [generated, "pre-opt"]]
    else:
        pattern = rb"\bfn (?:\([^\n]*\)(?:\.|->))?" + re.escape(witness.encode()) + rb"\("
        spans = {str(match.start()) for match in re.finditer(pattern, source.read_bytes())}
        file = source.name.encode()
        (row,) = [line for line, cols in rows if cols[9:11] == ["base", "pre-opt"]
                  and cols[5] in spans and cols[4] != "-"
                  and bytes.fromhex(cols[4]).rsplit(b"/", 1)[-1] == file]
    return row


def delete_witness(changed, source, witness, tape, frames):
    row = witness_row(tape, source, witness)
    ordinal = int(row.split("\t")[2])
    at, size = base_frame(frames, ordinal)
    (changed / "graphs.tsv").write_text(tape.replace(row, "", 1))
    (changed / "graphs.rows").write_bytes(frames[:at] + frames[at + size + 4:])
    refused(changed, witness)
    return at, ordinal


if sys.argv[2] == "--delete-witness":
    source, witness, *captures = sys.argv[3:]
    for capture in map(Path, captures):
        with tempfile.TemporaryDirectory(prefix="lower-slice-") as scratch:
            changed = Path(scratch)
            shutil.copyfile(capture / "core-0.ksc", changed / "core-0.ksc")
            tape = (capture / "graphs.tsv").read_text()
            frames = (capture / "graphs.rows").read_bytes()
            delete_witness(changed, Path(source), witness, tape, frames)
            print(f"{capture}: deleted {witness} refused")
    sys.exit(0)

arrays, fallback, cleanup = map(Path, sys.argv[2:])
source = Path(__file__).with_name("input") / "arrays.kova"
tape = (arrays / "graphs.tsv").read_text()
frames = (arrays / "graphs.rows").read_bytes()
with tempfile.TemporaryDirectory(prefix="lower-slice-") as scratch:
    changed = Path(scratch)
    shutil.copyfile(arrays / "core-0.ksc", changed / "core-0.ksc")
    at, ordinal = delete_witness(changed, source, "projected", tape, frames)
    (changed / "graphs.tsv").write_text(tape)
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

    # The graph's sanitizer tag is a produced row, so changing it must fail
    # even if the TSV claims transport rewrote this body.
    altered[body] ^= 1
    (changed / "graphs.rows").write_bytes(altered)
    transport = witness_row(tape, source, "projected").replace("\tpre-opt\t", "\ttransport\t", 1)
    (changed / "graphs.tsv").write_text(tape + transport)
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
