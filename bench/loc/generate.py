#!/usr/bin/env python3
"""Generate the LOC rows' synthetic tree: deterministic, mixed extensions, with the directories and links a counter
must skip. OUT must not exist. The frozen inputs are `--files 5000` (loc/5000) and `--files 200000` (loc/200000),
both with the default seed."""

import argparse
from pathlib import Path
import random

# Repeated snippets need not be valid programs, but exercise the lexical paths.
SNIPPETS = {
    "c": b'// comment\nchar *s = "/* text */";\n/* block\nend */\n',
    "cpp": b'// comment\nauto s = "/* text */";\n/* block\nend */\n',
    "go": b'// comment\ns := `raw\n// text`\n/* block\nend */\n',
    "rs": b'// comment\n/* outer /* inner */\nend */\nlet s = "// text";\n',
    "zig": b'// comment\nconst s = "// text";\n',
    "py": b'# comment\ns = """text\n# text\n"""\n',
    "js": b'// comment\nconst s = `raw\n// text`;\n/* block */\n',
    "ts": b'// comment\nlet s: string = `raw\n// text`;\n/* block */\n',
    "java": b'// comment\nString s = "// text";\n/* block\nend */\n',
    "kova": b'// comment\n/* outer /* inner */\nend */\nlet s = "// text"\n',
    "sh": b'# comment\nprintf "%s" "# text"\necho a#b\n',
    "md": b'## Title\n<!-- hidden\n-->\n`<!-- literal -->`\n',
    "json": b'{"message":"/* text */", "answer":42}\n',
    "yaml": b'# comment\na: abc#def\nb: "# text"\n',
    "toml": b'# comment\nx = """text\n# text\n"""\n',
    "html": b'<!-- block\nend -->\n<a title="<!-- text">link</a>\n',
    "css": b'/* block\nend */\na { content: "/* text */"; }\n',
    "lua": b'-- comment\n--[[ block\nend ]]\nlocal s = "-- text"\n',
    "rb": b'# comment\ns = "# text"\n',
    "sql": b'-- comment\n/* outer /* inner */\nend */\nSELECT \'-- text\';\n',
}
SEED = 960


def generate(out, files, seed=SEED):
    out.mkdir(parents=True)
    randomizer = random.Random(seed)
    extensions = tuple(SNIPPETS)
    for i in range(files):
        if i % 100 == 0:
            directory = out / f"tree-{i // 10000:02}" / f"dir-{i // 100:04}"
            directory.mkdir(parents=True)
        ext = randomizer.choice(extensions)
        size = randomizer.randrange(2048, 18433)
        unit = SNIPPETS[ext] + b"\n"
        if i % 11 == 0:
            unit = unit.replace(b"\n", b"\r\n")
        body = unit * (size // len(unit))
        if i % 9 == 0:
            body = body.rstrip(b"\r\n")
        if i % 257 == 0:
            body += b"\n\xff"
        if i % 509 == 0:
            body = b""
        (directory / f"file-{i:06}.{ext}").write_bytes(body)
    for name in (".hidden", "node_modules", "target", "zig-out", ".zig-cache"):
        skip = out / name
        skip.mkdir()
        (skip / "ignored.c").write_bytes(b"ignored\n")
    (out / ".hidden.py").write_bytes(b"ignored\n")
    (out / "unknown.txt").write_bytes(b"ignored\n")
    (out / "link").symlink_to("tree-00", target_is_directory=True)
    (out / "loop").symlink_to(".", target_is_directory=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("out", type=Path)
    parser.add_argument("--files", type=int, default=5000)
    parser.add_argument("--seed", type=int, default=SEED)
    args = parser.parse_args()
    if args.files < 1:
        parser.error("--files must be positive")
    generate(args.out, args.files, args.seed)


if __name__ == "__main__":
    main()
