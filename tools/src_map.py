#!/usr/bin/env python3
"""Index the compiler source tree, with summaries from its module doc comments."""

import argparse
from itertools import groupby
from pathlib import Path
import re
import sys

SRC = Path(__file__).resolve().parents[1] / "src"
# The paths it reads, from the repository root: `test.py fast` runs it after a change to one.
READS = r"src/"
MAP = SRC / "MAP.md"
REGENERATE = "python3 tools/src_map.py"
SOURCE_SUFFIXES = {".zig", ".kova", ".c", ".h", ".s", ".S", ".inc", ".py", ".sh"}
# A period inside inline code (such as `.error`) does not end a sentence.
SENTENCE_END = re.compile(r"`[^`]*`|[.!?](?=\s|$)")


def summary(path):
    parts = []
    with path.open(encoding="utf-8") as source:
        for line in source:
            if not line.startswith("//!"):
                break
            text = line[3:].strip()
            if not text and parts:
                break
            if text:
                parts.append(text)
    paragraph = " ".join(parts)
    if not paragraph and path.suffix == ".zig":
        raise ValueError(f"{path.relative_to(SRC)}: missing //! header")
    for match in SENTENCE_END.finditer(paragraph):
        if not match[0].startswith("`"):
            return paragraph[:match.end()]
    return paragraph


def render():
    paths = sorted(
        (path for path in SRC.rglob("*")
         if path.suffix in SOURCE_SUFFIXES and path.is_file()
        ),
        key=lambda path: (path.parent.as_posix(), path.name),
    )
    lines = [
        "# Compiler source map",
        "",
        "Source files by directory, with summaries from `//!` headers when present.",
        f"Regenerate from the repo root with `{REGENERATE}`.",
        "See [Compiler source](../design/compiler/README.md) for the pipeline and entry points.",
    ]
    for parent, files in groupby(paths, key=lambda path: path.parent):
        directory = parent.relative_to(SRC).as_posix()
        lines.extend(["", f"## {directory if directory != '.' else 'src/'}", ""])
        for path in files:
            link = f"- [`{path.name}`]({path.relative_to(SRC).as_posix()})"
            text = summary(path)
            lines.append(f"{link} — {text}" if text else link)
    return ("\n".join(lines) + "\n").encode("utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="fail if the checked-in map needs regeneration")
    args = parser.parse_args()
    try:
        expected = render()
        if not args.check:
            MAP.write_bytes(expected)
        elif not MAP.is_file() or MAP.read_bytes() != expected:
            raise ValueError(f"src/MAP.md is stale; run `{REGENERATE}` from the repo root")
    except (OSError, ValueError) as err:
        print(f"src_map: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
