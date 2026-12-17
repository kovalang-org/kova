#!/usr/bin/env python3
"""Corrupt one compared row at a time and require a difference at that row.

Arguments: [--reader|--foreign|--edge PAIR|--constant-run] plan_slice, recording
 std-prefix.image, std source directory, and a capture directory. Use --reader
 with reader_buffer.kova, --foreign with c_narrow_args_program, --edge with a
 call edge such as '(0,1)', or --constant-run with a repeated constant digest.
 Use no option with an unfinished plan.
"""

from pathlib import Path
import os
import resource
import shutil
import struct
import subprocess
import sys
import tempfile


def ordinal_of(lines, kind, spelling):
    [ordinal] = [
        int(fields[2])
        for line in lines
        if (fields := line.split("\t"))[:2] == [kind, "0"] and spelling in fields[3]
    ]
    return ordinal


def flip_frame(original, ordinal, byte):
    frames = bytearray(original)
    assert frames[:4] == b"CGI3"
    at = 4
    while (size := struct.unpack_from("<I", frames, at)[0]):
        lane, frame_ordinal, kind, part = struct.unpack_from("<IIII", frames, at + 4)
        if (lane, frame_ordinal, kind) == (0, ordinal, 2):
            assert byte < part
            frames[at + 20 + byte] ^= 1
            return frames
        at += 4 + size
    raise SystemExit(f"missing frame {ordinal} in control input")


def require_difference(program, prefix, std, source, mode, kind, ordinal, lines, frames):
    with tempfile.TemporaryDirectory(prefix="plan-control-") as scratch:
        changed = Path(scratch)
        for name in ("core-0.ksc", "warm-0.ksw"):
            if (source / name).is_file():
                shutil.copyfile(source / name, changed / name)
        (changed / "graphs.tsv").write_text("\n".join(lines) + "\n")
        (changed / "graphs.rows").write_bytes(frames)
        run = subprocess.run(
            [program, mode, prefix, std, changed],
            env={**os.environ, "KOVA_SLICE_VERBOSE": "1"},
            capture_output=True,
            text=True,
        )
        if (
            run.returncode == 0
            or f"{kind}:{ordinal} DIFFERS" not in run.stdout
            or (mode == "sweep" and " SKIPPED: " not in run.stdout)
        ):
            raise SystemExit(run.stdout + run.stderr)
        print(f"plan_slice: tampered {kind}:{ordinal} rejected by {mode}")


def main():
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    args = sys.argv[1:]
    control = args.pop(0) if args[0].startswith("--") else None
    edge = args.pop(0) if control == "--edge" else None
    program, prefix, std, source = map(Path, args)
    lines = (source / "graphs.tsv").read_text().splitlines()
    frames = (source / "graphs.rows").read_bytes()

    def check(mode, kind, ordinal, new_lines=lines, new_frames=frames):
        require_difference(program, prefix, std, source, mode, kind, ordinal, new_lines, new_frames)

    if control == "--foreign":
        widened = ordinal_of(lines, "import", '"widen_i8"')
        callback = ordinal_of(lines, "callback", "_back_narrow")
        # Byte 10 is the sign bit of the first lane in a foreign prototype.
        check("receipt", "import", widened, new_frames=flip_frame(frames, widened, 10))
        check("receipt", "callback", callback, new_frames=flip_frame(frames, callback, 10))
        exported = ordinal_of(lines, "export", '"back_narrow"')
        key = f"export\t0\t{exported}\t"
        changed = [line.replace('"back_narrow"', '"wrong"') if line.startswith(key) else line for line in lines]
        check("receipt", "export", exported, new_lines=changed)
    elif control == "--reader":
        reader = ordinal_of(lines, "binding", '"FA0:MA0:10:ByteReader4:read"')
        check("receipt", "binding", reader, new_frames=flip_frame(frames, reader, 0))
    elif control == "--edge":
        ordinal = ordinal_of(lines, "edge", edge)
        key = f"edge\t0\t{ordinal}\t"
        changed = [f"{key}(0,0)" if line.startswith(key) else line for line in lines]
        check("receipt", "edge", ordinal, new_lines=changed)
    elif control == "--constant-run":
        seen = set()
        for line in lines:
            if not line.startswith("plan-constant\t0\t"):
                continue
            kind, _, ordinal, digest = line.split("\t")
            if digest in seen:
                at = int(ordinal)
                check("receipt", kind, at, new_frames=flip_frame(frames, at, 0))
                break
            seen.add(digest)
        else:
            raise SystemExit("no separate constant rows with the same digest")
    elif control is None:
        lane = 0xFFFFFFFF
        check("sweep", "lane", lane, new_frames=flip_frame(frames, lane, 0))
    else:
        raise SystemExit(f"unknown control: {control}")


if __name__ == "__main__":
    main()
