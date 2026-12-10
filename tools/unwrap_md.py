#!/usr/bin/env python3
"""Unwrap hard-wrapped Markdown prose: one line per paragraph and per list item.

    unwrap_md.py [--check] PATH...

A PATH is a Markdown file or a directory (its *.md files, recursively). Without --check, each file
whose prose is hard-wrapped is rewritten in place; with --check, nothing is written: each line that
continues the prose line before it prints as `FILE:LINE: hard-wrapped prose`, and the exit status is 1.

It only ever joins a prose line to the prose line before it in the same paragraph or list item,
with one space and the continuation's indent dropped, so the rendering is unchanged and the text
differs only in whitespace. Never joined, and never absorbing the next line: fenced code (``` or
~~~, any length), YAML frontmatter, headings, setext underlines and the line before them, table
rows, block quotes, HTML lines and comments, indented code blocks, thematic breaks and link
reference definitions. A line ending with a hard break (two spaces or a backslash) doesn't absorb
the next line. A line starting a list item, or a line with a recognized label
(`− `, `Why A:`, `Confidence:`, `Easiest to reverse:`, `Evidence:`), stays at the
start of its line but takes the lines that continue it.
"""

import argparse
from pathlib import Path
import re
import sys

# The Markdown `test.py fast` checks with --check after a change to it, the changed files alone: hand-written
# Markdown outside docs/ (check_docs.py checks docs/), not generated or vendored, nor the text a ported program
# embeds byte for byte.
READS = (r'(?!docs/|vendor/|src/MAP\.md$|lib/std/password_kdf/monocypher/|bench/ap[e]/[^/]+/framework/'
         r'|AGENTS\.md$).*\.md$')

FENCE = re.compile(r"(`{3,}|~{3,})(.*)")
LIST_ITEM = re.compile(r"(?:[-*+]|\d{1,9}[.)])(?=[ \t]|$)")
QUESTION_LINE = re.compile(r"−|Why [A-Z]:|Confidence:|Easiest to reverse:|Evidence:")
UNDERLINE = re.compile(r"(?:=+|-+)[ \t]*")  # setext; also `---`, a thematic break
BREAK = re.compile(r"([-*_])(?:[ \t]*\1){2,}[ \t]*")  # thematic break
TABLE_DELIMITER = re.compile(r"\|?[ \t]*:?-+:?[ \t]*(?:\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*")
LINK_DEFINITION = re.compile(r"\[[^\]]+\]:")
INDENTED_CODE = 4


def indent_of(line: str) -> int:
    return len(line.expandtabs(4)) - len(line.expandtabs(4).lstrip(" "))


def frontmatter_end(lines: list[str]) -> int:
    """The number of YAML frontmatter lines at the start of the file (0 if none)."""
    if lines and lines[0].rstrip() == "---":
        for i in range(1, len(lines)):
            if lines[i].rstrip() in ("---", "..."):
                return i + 1
    return 0


def continuations(lines: list[str]) -> list[int]:
    """The 0-based indices of the lines that continue the prose line before them."""
    found: list[int] = []
    fence = ""  # the opening fence's run (its character, at least its length), while in fenced code
    comment = False  # inside a multi-line <!-- --> comment
    html = table = False  # an HTML block or a table, which runs to the next blank line
    code_indent = 0  # inside an indented code block: its least indent
    items: list[int] = []  # the content indent of each open list item, innermost last
    blank = True  # the line before was blank (or the file starts)
    absorbs = False  # the line before is prose this line may continue
    start = frontmatter_end(lines)

    for i in range(start, len(lines)):
        line = lines[i]
        text = line.strip()
        after_blank, blank = blank, not text
        could_join, absorbs = absorbs, False
        if fence:
            if text.startswith(fence) and not text.strip(fence[0]):
                fence = ""
            continue
        if comment:
            comment = "-->" not in line
            continue
        if blank:
            html = table = False
            continue
        indent = indent_of(line)
        if code_indent:
            if indent >= code_indent:
                continue
            code_indent = 0
        if after_blank:
            while items and items[-1] > indent:
                items.pop()
        if not could_join and indent >= (items[-1] if items else 0) + INDENTED_CODE:
            code_indent = (items[-1] if items else 0) + INDENTED_CODE
            continue
        if m := FENCE.match(text):
            if m[1][0] == "~" or "`" not in m[2]:
                fence = m[1]
                continue
        if html or table:
            continue
        if text.startswith("<"):
            if text.startswith("<!--"):
                comment = "-->" not in text[4:]
            elif not could_join:
                html = True  # an HTML block; mid-paragraph, `<` is inline HTML: the line alone stays put
            continue
        following = lines[i + 1].strip() if i + 1 < len(lines) else ""
        if following and "|" in following and TABLE_DELIMITER.fullmatch(following):
            table = True
            continue
        if (text[0] in "#>|" or LINK_DEFINITION.match(text) or UNDERLINE.fullmatch(text) or BREAK.fullmatch(text)
                or (following and UNDERLINE.fullmatch(following))):
            continue
        hard_break = line.endswith(("  ", "\\"))
        if m := LIST_ITEM.match(text):
            marker_end = indent + m.end()
            while items and items[-1] > indent:
                items.pop()
            rest = line.expandtabs(4)[marker_end:]
            gap = len(rest) - len(rest.lstrip(" "))
            items.append(marker_end + (gap if 1 <= gap <= 4 and rest.strip() else 1))
            absorbs = bool(rest.strip()) and not hard_break
            continue
        if could_join and not QUESTION_LINE.match(text):
            found.append(i)
        absorbs = not hard_break
    return found


def unwrap(text: str) -> str:
    """`text` with each prose continuation line joined to the line before it."""
    lines = text.split("\n")
    joined = set(continuations(lines))
    out: list[str] = []
    for i, line in enumerate(lines):
        if i in joined:
            out[-1] = out[-1].rstrip() + " " + line.lstrip()
        else:
            out.append(line)
    return "\n".join(out)


def markdown_files(paths: list[Path]) -> list[Path]:
    files: list[Path] = []
    for p in paths:
        if p.is_dir():
            files.extend(sorted(p.rglob("*.md")))
        elif p.is_file():
            files.append(p)
        else:
            raise FileNotFoundError(f"path not found: {p}")
    return files


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--check", action="store_true", help="report hard-wrapped lines; write nothing")
    parser.add_argument("paths", nargs="+", type=Path, help="Markdown files or directories")
    args = parser.parse_args(argv)
    try:
        files = markdown_files(args.paths)
    except FileNotFoundError as exc:
        print(f"unwrap_md: {exc}", file=sys.stderr)
        return 2
    wrapped = 0
    for path in files:
        text = path.read_text(encoding="utf-8")
        if args.check:
            for i in continuations(text.split("\n")):
                print(f"{path}:{i + 1}: hard-wrapped prose")
                wrapped += 1
        elif (new := unwrap(text)) != text:
            path.write_text(new, encoding="utf-8")
            print(f"unwrapped {path}")
    if wrapped:
        print(f"unwrap_md: {wrapped} hard-wrapped line(s); fix with: tools/unwrap_md.py PATH...",
              file=sys.stderr)
    return 1 if wrapped else 0


if __name__ == "__main__":
    raise SystemExit(main())
