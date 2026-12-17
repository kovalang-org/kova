#!/usr/bin/env python3
"""Negative controls for graph-only equality and required witnesses.

Run with the lower_slice binary, installed std prefix and std source directory,
then the arrays and cleanup development captures (each ending in /one).
To check a witness without recorded Plan rows, then delete it on both sides:

    controls.py LOWER_SLICE STD_PREFIX STD_DIR --delete-witness SOURCE NAME CAPTURE [CAPTURE ...]

For a generated entry, pass `-` as SOURCE and `SCOPE/NAME` as NAME.
For a test body, pass the test title as NAME.
For a written function with one lexical closure, use `closure/FUNCTION`.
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
program, prefix, std_dir = sys.argv[1:4]
args = sys.argv[4:]


def receipt(capture, *flags):
    return subprocess.run([program, "receipt", prefix, std_dir, *flags, capture], capture_output=True, text=True)


def base_frame(frames, ordinal):
    at = 4
    while (size := struct.unpack_from("<I", frames, at)[0]):
        if struct.unpack_from("<III", frames, at + 4) == (0, ordinal, 0):
            return at, size
        at += size + 4
    raise SystemExit(f"missing frame {ordinal} in control input")


def refused(capture, witness):
    run = receipt(capture, f"--require={witness}")
    if run.returncode == 0 or f"required witness {witness} matched 0 times" not in run.stdout:
        raise SystemExit(run.stdout + run.stderr)
    return run.stdout


def witness_row(tape, source, witness):
    rows = [(line, line.split("\t")) for line in tape.splitlines(keepends=True)
            if line.startswith("graph\t0\t")]
    if "/" in witness and not witness.startswith("closure/"):
        generated = ":".join(part.encode().hex() for part in witness.split("/", 1))
        (row,) = [line for line, cols in rows if cols[7] == "generated" and cols[9:11] == [generated, "pre-opt"]]
    else:
        if source is None:
            raise SystemExit("a written witness needs its source file")
        lexical = witness.startswith("closure/")
        name = witness.removeprefix("closure/")
        receiver = rb"(?:\([^\n]*\)(?:\.|->)|[A-Za-z_]\w*(?:<[^\n]+>)?\.)?"
        pattern = rb"\bfn " + receiver + re.escape(name.encode()) + rb"(?:<[^>\n]+>)?\("
        text = source.read_bytes()
        spans = {str(match.start()) for match in re.finditer(pattern, text)}
        test_pattern = rb'\btest "' + re.escape(name.encode()) + rb'"'
        test_spans = {str(match.start()) for match in re.finditer(test_pattern, text)}
        file_name = source.name.encode()
        (row,) = [line for line, cols in rows if cols[9:11] == ["base", "pre-opt"]
                  and cols[4] != "-"
                  and bytes.fromhex(cols[4]).rsplit(b"/", 1)[-1] == file_name
                  and (cols[7].startswith("closure/function/") and cols[7].split("/")[2].split(":")[0] in spans
                       if lexical else cols[5] in (test_spans if cols[7] == "test_body" else spans))]
    return row


def delete_witness(changed, source, witness, tape, frames):
    row = witness_row(tape, source, witness)
    ordinal = int(row.split("\t")[2])
    at, size = base_frame(frames, ordinal)
    (changed / "graphs.tsv").write_text(tape.replace(row, "", 1))
    (changed / "graphs.rows").write_bytes(frames[:at] + frames[at + size + 4:])
    refused(changed, witness)
    return at, ordinal


def pre_opt_only(frames):
    assert frames[:4] == b"CGI3"
    out = bytearray(frames[:4])
    at = 4
    while (size := struct.unpack_from("<I", frames, at)[0]):
        end = at + 4 + size
        if struct.unpack_from("<I", frames, at + 12)[0] == 0:
            out.extend(frames[at:end])
        at = end
    return bytes(out) + frames[at:at + 4]


if args[0] == "--delete-witness":
    source, witness, *captures = args[1:]
    for capture in map(Path, captures):
        with tempfile.TemporaryDirectory(prefix="lower-slice-") as scratch:
            changed = Path(scratch)
            shutil.copyfile(capture / "core-0.ksc", changed / "core-0.ksc")
            tape = "".join(line for line in (capture / "graphs.tsv").read_text().splitlines(keepends=True)
                           if line.startswith("graph\t") and "\tpre-opt\t" in line)
            frames = pre_opt_only((capture / "graphs.rows").read_bytes())
            (changed / "graphs.tsv").write_text(tape)
            (changed / "graphs.rows").write_bytes(frames)
            run = receipt(changed, f"--require={witness}")
            if run.returncode != 0:
                raise SystemExit(run.stdout + run.stderr)
            delete_witness(changed, None if source == "-" else Path(source), witness, tape, frames)
            print(f"{capture}: {witness} compared without Plan rows; paired deletion refused")
    sys.exit(0)

arrays, cleanup = map(Path, args)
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
    run = receipt(changed, "--require=projected")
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
    result = receipt(changed)
    if result.returncode == 0 or f"frame {ordinal} DIFFERS" not in result.stdout:
        raise SystemExit(result.stdout + result.stderr)

print("lower_slice: omitted inputs ignored; tampered graph/call ABI and deleted witnesses refused")
