#!/usr/bin/env python3
"""Check local Markdown links, literal repository paths and copies of sample sources; never fetch URLs."""

import argparse
from functools import cache
from html import unescape
from html.parser import HTMLParser
import os
from pathlib import Path
import re
import string
import subprocess
import sys
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[1]
# The paths it reads, from the repository root: `test.py fast` runs it after a change to one;
# every path: a link or a literal path may name any file, or a line of it.
READS = r''
REPO_PREFIX = r"(?:lib|tests|tools|vendor|bench|design|src|cmd)/"
SRC_PREFIX = r"(?:opt|checker|native|emit)/"  # from the compiler's sources, src/
# In the language's design and guides a path like these is in a reader's package, not in this repository.
PACKAGE_PATH = re.compile(r"(?:src|cmd)/")
LANGUAGE_DOCS = ("design", "docs")
PATH_PREFIX = re.compile(rf"(?:/|(?:\.\.?/)*)(?:{REPO_PREFIX}|{SRC_PREFIX})")
# Commands, templates, globs and paths under shell variables aren't literal paths.
CODE_PATH = re.compile(r"[\w./@+%'-]+(?::\d+(?::\d+)?)?")
# Nor is a path with a part in capitals, as `tests/cases/SUBJECT/NAME`: the part stands for a name.
PLACEHOLDER = re.compile(r"(?:^|/)[A-Z][A-Z0-9_]*(?:/|:|$)")
CODE = re.compile(r"(?<![\\`])(`+)(?!`)(.*?)(?<!`)\1(?!`)", re.DOTALL)
HEADING = re.compile(r"^ {0,3}(#{1,6})(?:[ \t]+(.*)|$)")
SETEXT = re.compile(r" {0,3}(=+|-+)[ \t]*")
# Section markers start the heading; mentioning history in a live heading is not an exemption.
HISTORY = re.compile(r"(?:Historical|Rejected)\b", re.I)
PIN = re.compile(r"\b(?:(?:commit|revision|checkout|pinned to)\s+(?:`[0-9a-f]{7,40}`|[0-9a-f]{40}\b)"
                 r"|(?:at|from)\s+`[0-9a-f]{7,40}`)", re.I)
FENCE = re.compile(r"^ {0,3}(?:(`{3,})[^`]*|(~{3,}).*)$")
BRACKET = re.compile(r"\\[" + re.escape(string.punctuation) + r"]|[\[\]]")
DEFINITION = re.compile(r"^ {0,3}\[(?:\\.|[^\[\]\\\n])+\]:\s*", re.M)
TITLE = r'''(?:"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'|\((?:\\.|[^()\\])*\))'''
LINK_END = re.compile(rf"(?:\s+{TITLE})?\s*\)")
DEFINITION_END = re.compile(rf"(?:[ \t]+{TITLE})?[ \t]*(?=\n|$)")
TAG = re.compile(r'''<[a-z][\w:-]*(?:\s+(?:[^'"<>]|"[^"]*"|'[^']*')*)?\s*/?>''', re.I)
EXTERNAL = re.compile(r"^(?:[a-z][a-z0-9+.-]*:|//)", re.I)


def documents(root):
    markdown_dirs = tuple(root / name for name in ("design", "docs", "design/compiler", "tests/cases"))
    for directory in markdown_dirs:
        yield from sorted(directory.glob("*.md"))
    yield from sorted(path for path in root.glob("tests/cases/*/*.md") if path.name != "README.md")
    readmes = subprocess.check_output(
        ["git", "ls-files", "-z", "--deduplicate", "--", "README.md", ":(glob)**/README.md"], cwd=root,
    )
    for name in readmes.split(b"\0"):
        if name:
            path = root / os.fsdecode(name)
            if path.parent not in markdown_dirs and path.is_file():
                yield path


def without_code(text, replacement="\0"):
    return CODE.sub(lambda m: replacement * len(m[0]), text)


@cache
def markdown(path):
    """Mask fenced examples and comments without changing line numbers."""
    lines = []
    fence = ""
    comment = False
    for line in path.read_text(encoding="utf-8").splitlines():
        if fence:
            if re.fullmatch(rf" {{0,3}}{fence[0]}{{{len(fence)},}}[ \t]*", line):
                fence = ""
            lines.append("")
            continue
        if comment:
            _, end, line = line.partition("-->")
            comment = not end
        elif marker := FENCE.match(line):
            fence = marker[1] or marker[2]
            lines.append("")
            continue
        while (start := without_code(line).find("<!--")) != -1:
            _, end, rest = line[start:].partition("-->")
            line = line[:start] + rest
            comment = not end
        lines.append(line)
    return lines


def headings(lines):
    paragraph = None
    for index, line in enumerate(lines):
        if heading := HEADING.fullmatch(line):
            title = re.sub(r"(?:^|[ \t]+)#+[ \t]*$", "", heading[2] or "").strip()
            yield index, index, len(heading[1]), title
            paragraph = None
        elif underline := SETEXT.fullmatch(line):
            if paragraph is not None:
                title = " ".join(s.strip() for s in lines[paragraph:index])
                yield paragraph, index, 1 if underline[1][0] == "=" else 2, title
            paragraph = None
        elif not line.strip() or re.match(r" {0,3}(?:[>|]|[-*+]\s|\d+[.)]\s)| {4}|\t", line):
            paragraph = None
        elif paragraph is None:
            paragraph = index


def destination(text, start):
    """Read a Markdown destination, including escaped and balanced parentheses."""
    if text[start:start + 1] == "<":
        if angle := re.match(r"<((?:\\.|[^<>\n\\])*)>", text[start:]):
            return angle[1], start + angle.end()
        return "", start
    depth = 0
    pos = start
    while pos < len(text):
        c = text[pos]
        if c == "\\" and pos + 1 < len(text) and text[pos + 1] in string.punctuation:
            pos += 2
            continue
        if c.isspace() or (c == ")" and not depth):
            break
        depth += (c == "(") - (c == ")")
        pos += 1
    return ("", start) if depth else (text[start:pos], pos)


def inline_links(text):
    brackets = []
    limit = 0
    for token in BRACKET.finditer(without_code(text)):
        pos = token.start()
        if pos < limit:
            continue
        if token[0] == "[":
            brackets.append(pos)
        elif token[0] == "]" and brackets:
            label = brackets.pop()
            if text[pos + 1:pos + 2] == "(":
                start = pos + 2
                while start < len(text) and text[start].isspace():
                    start += 1
                dest, end = destination(text, start)
                if close := LINK_END.match(text, end):
                    limit = close.end()
                    yield label, pos, limit, dest


class Tags(HTMLParser):
    def __init__(self, tag):
        super().__init__(convert_charrefs=False)
        self.attrs = {}
        self.feed(tag)

    def handle_starttag(self, tag, attrs):
        self.attrs = dict(attrs)
        if tag != "a":
            self.attrs.pop("href", None)
            self.attrs.pop("name", None)
        if tag != "img":
            self.attrs.pop("src", None)


@cache
def anchors(path):
    lines = markdown(path)
    names = set()
    for _, _, _, title in headings(lines):
        rendered = list(title)
        prose = without_code(title)
        for emphasis in re.finditer(r"(?<![\w\\])(_{1,3})(?![\s_])(.+?)(?<![\s_])\1(?!\w)", prose):
            first, last = emphasis.span(2)
            rendered[emphasis.start():first] = "\0" * len(emphasis[1])
            rendered[last:emphasis.end()] = "\0" * len(emphasis[1])
        for start, label_end, end, _ in inline_links(title):
            rendered[start] = "\0"
            rendered[label_end:end] = "\0" * (end - label_end)
        # HTML tags disappear, but angle brackets and their contents in code remain visible.
        for tag in TAG.finditer(prose):
            rendered[tag.start():tag.end()] = "\0" * len(tag[0])
        base = "".join(c if c != " " else "-" for c in unescape("".join(rendered)).lower()
                       if c.isalnum() or c in " _-")
        slug = base
        suffix = 0
        while slug in names:
            suffix += 1
            slug = f"{base}-{suffix}"
        names.add(slug)
    for line in lines:
        for tag in TAG.finditer(without_code(line)):
            attrs = Tags(tag[0]).attrs
            names.update(value for key in ("name", "id") if (value := attrs.get(key)))
    return names


def target_error(root, doc, dest, code=False):
    if not code and EXTERNAL.match(dest):
        return None
    if code:
        name = dest.split(":", 1)[0]
        fragment = ""
        prefix = root
        if re.match(SRC_PREFIX, name):
            prefix = root / "src"
        if name.startswith(("./", "../")):
            prefix = doc.parent
    else:
        name, _, fragment = dest.partition("#")
        name = unquote(name.partition("?")[0])
        prefix = root if name.startswith("/") else doc.parent
    path = prefix / name.lstrip("/") if name else doc
    if not path.exists() or (name.endswith("/") and not path.is_dir()) or not path.resolve().is_relative_to(root):
        return "missing path"
    if fragment:
        if path.is_dir():
            path = path / "README.md"
        fragment = unquote(fragment)
        if not path.is_file() or not path.resolve().is_relative_to(root):
            return "missing anchor"
        if path.suffix.lower() == ".md":
            if fragment not in anchors(path):
                return "missing anchor"
        elif match := re.fullmatch(r"L([1-9]\d*)(?:-L([1-9]\d*))?", fragment):
            with path.open(encoding="utf-8", errors="replace") as source:
                size = sum(1 for _ in source)
            if not int(match[1]) <= int(match[2] or match[1]) <= size:
                return "missing anchor"
        else:
            return "missing anchor"
    return None


def first_paragraph(lines, heading_lines):
    start = next((i for i, line in enumerate(lines) if line.strip() and i not in heading_lines), len(lines))
    end = next((i for i in range(start, len(lines)) if not lines[i].strip() or i in heading_lines), len(lines))
    return "\n".join(lines[start:end])


def findings(root, doc):
    if doc == root / "design/samples.md":
        samples = re.findall(r"^```rust\n(.*?)^```$", doc.read_text(encoding="utf-8"), re.M | re.S)
        for case in ("tooling/report/report.kova", "concurrency/spawn_borrows_gallery/src/gallery.kova"):
            source = root / "tests/cases" / case
            if not source.is_file() or source.read_text(encoding="utf-8") not in samples:
                yield 1, "expected a fenced copy of", source.relative_to(root)

    lines = markdown(doc)
    package_paths = doc.parent in [root / name for name in LANGUAGE_DOCS]
    sections = {start: (end, level, title) for start, end, level, title in headings(lines)}
    heading_lines = {i for start, (end, _, _) in sections.items() for i in range(start, end + 1)}
    # A hash on its own is not a pin (it could be an example or a checksum).
    if PIN.search(first_paragraph(lines, heading_lines)):
        return

    historical = None
    index = 0
    while index < len(lines):
        if index in sections:
            _, level, title = sections[index]
            if historical is not None and level <= historical:
                historical = None
            if historical is None and HISTORY.match(title):
                historical = level
        if historical is not None or not lines[index].strip():
            index += 1
            continue
        # A wrapped link, reference definition or code span can cross a line but not a block.
        end = index + 1
        while end < len(lines) and lines[end].strip() and end not in sections:
            end += 1
        block = "\n".join(lines[index:end])
        refs = [(m.start(), dest, True) for m in CODE.finditer(block)
                if PATH_PREFIX.match(dest := m[2].strip()) and CODE_PATH.fullmatch(dest)
                and not PLACEHOLDER.search(dest) and not (package_paths and PACKAGE_PATH.match(dest))]
        refs.extend((pos, dest, False) for pos, _, _, dest in inline_links(block))
        prose = without_code(block)
        for ref in DEFINITION.finditer(prose):
            dest, pos = destination(block, ref.end())
            if dest and DEFINITION_END.match(block, pos):
                refs.append((ref.start(), dest, False))
        for tag in TAG.finditer(prose):
            attrs = Tags(tag[0]).attrs
            refs.extend((tag.start(), attrs[key], False) for key in ("href", "src") if attrs.get(key))
        for offset, dest, code in sorted(refs):
            if not code:
                dest = unescape(BRACKET.sub(lambda m: m[0][1:] if m[0].startswith("\\") else m[0], dest))
            if error := target_error(root, doc, dest, code):
                yield index + 1 + block.count("\n", 0, offset), error, dest
        index = end


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", required=True, help="report broken paths and anchors")
    parser.parse_args()
    docs = list(documents(ROOT))
    failed = 0
    for doc in docs:
        if not doc.is_file():
            print(f"{doc.relative_to(ROOT)}: missing document", file=sys.stderr)
            failed += 1
            continue
        for line, error, dest in findings(ROOT, doc):
            print(f"{doc.relative_to(ROOT)}:{line}: {error}: {dest}", file=sys.stderr)
            failed += 1
    if failed:
        print(f"doc links: {failed} broken reference(s)", file=sys.stderr)
        return 1
    print(f"doc links: OK ({len(docs)} files)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
