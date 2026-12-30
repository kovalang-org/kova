#!/usr/bin/env python3
"""Verify docs/*.md files: static rules (no em dashes or hidden `# ` lines; short, plain, unique `## ` headings;
no hard-wrapped prose, as unwrap_md.py --check; `borrow`, never lend or loan; resolving `kova doc`
cross-references; backticked kebab-case words name a topic or diagnostic code), then compile-check every
```kova block (with the preceding ```c c.h or ```js js.js block, if any, written beside it as that file; a ```kova test block is the
test file of the ```kova block before it, checked beside it as one module). On a host whose target the
compiler covers only in part (a target lane's, tests/cases/README.md "Other targets"), a block it refuses at a limit
it names for the target is "not yet", counted, not failed, by the case lanes' rule (`kova_output.target_refusal`). On
a host `kova` makes no code for yet, blocks are only checked, and the summary says so. A block that imports
`std::browser` is checked for `browser-wasm` and never run."""

import argparse
from concurrent.futures import ThreadPoolExecutor
from dataclasses import dataclass
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

import unwrap_md
from kova_output import built_targets, diagnostic_codes, target_refusal
import target_cases

ROOT = Path(__file__).resolve().parents[1]
FENCE_OPEN = re.compile(r"^ {0,3}(`{3,}|~{3,})(.*)$")
ERROR_ANNOTATION = re.compile(r"^kova\s+error\[([a-z0-9-]+)\]$")
TEST_DECL = re.compile(r'^[ \t]*test\s+"', re.M)
PAGE_IMPORT = re.compile(r'^import std::browser$', re.M)  # for a page alone
MAIN_DECL = re.compile(r'^[ \t]*(?:pub\s+)?fn\s+main\s*\(', re.M)
HEADING = re.compile(r"^ {0,3}##[ \t](.*)$")  # a `kova doc <topic>#<section>` section
MAX_SLUG_LEN = 24
TOPIC_ID = re.compile(r"[a-z][a-z0-9]*(?:-[a-z0-9]+)*")
KEBAB = re.compile(r"[a-z][a-z0-9]*(?:-[a-z0-9]+)+")
# How src/ spells diagnostic codes: a string literal of its own, or inside a whole message.
CODE_LITERAL = re.compile(r'"([a-z][a-z0-9]*(?:-[a-z0-9]+)+)"|\berror\[([a-z][a-z0-9]*(?:-[a-z0-9]+)+)\]')
CODE_SPAN = re.compile(r"(?<!`)(`+)(?!`)(.+?)(?<!`)\1(?!`)")
DOC_COMMAND = re.compile(r"\bkova doc ([^\s`]+)")
BESIDE_INFOS = {"c c.h": "c.h", "js js.js": "js.js"}
LEND_WORD = re.compile(r"\b(?:lend|lends|lent|lending|loan|loans)\b", re.I)  # one word: borrow
# Backticked kebab-case words in prose that are neither a topic id nor a diagnostic code: target names
# (`Target.name` in src/target/target.kova) and the form they take.
NOT_DIAGNOSTIC_CODES: frozenset[str] = frozenset({'os-arch', 'linux-arm64', 'macos-arm64', 'windows-arm64', 'linux-amd64',
                                                  'darwin-arm64', 'android-arm64', 'ios-arm64'})


@dataclass(frozen=True)
class CodeBlock:
    file: str
    line: int  # 1-indexed line of the opening ``` fence
    index: int  # 1-indexed kova block number within `file`
    code: str
    expected_error: str | None = None
    beside: tuple[str, str] | None = None  # the file of the preceding ```c c.h or ```js js.js block, and its text
    module: str | None = None  # of a ```kova test block, the ```kova block before it, its module's other file


@dataclass(frozen=True)
class Failure:
    file: str
    line: int
    index: int
    message: str
    not_yet: bool = False  # the compiler's limit on a partial host target, not the block's fault

    def format(self) -> str:
        loc = f"{self.file}:{self.line}"
        if self.index > 0:
            loc += f" (block #{self.index})"
        return f"{loc}: {self.message}"


@dataclass
class ParsedDoc:
    file: str
    topic_id: str | None  # frontmatter `id`
    slugs: set[str]  # `## ` section slugs
    blocks: list[CodeBlock]
    failures: list[Failure]  # file-local rule violations
    body: list[tuple[int, str]]  # (line number, line) after the frontmatter
    prose: list[tuple[int, str]]  # body lines outside fenced code blocks


@dataclass(frozen=True)
class DocIndex:
    topics: dict[str, frozenset[str]]  # topic id -> section slugs
    codes: frozenset[str]  # diagnostic codes the compiler can emit
    modules: frozenset[str]  # std module names, which bare `kova doc <name>` also accepts


def slugify(heading: str) -> str:
    """Section slug exactly as `kova doc` computes it."""
    out: list[str] = []
    need_dash = False
    for ch in heading:
        if ch.isascii() and ch.isalnum():
            if need_dash and out:
                out.append("-")
            need_dash = False
            out.append(ch.lower())
        elif ch in " \t-_":
            need_dash = True
    return "".join(out)


def heading_text(line: str) -> str | None:
    """The text of a `## ` heading line, without closing hashes."""
    m = HEADING.match(line)
    if not m:
        return None
    text = m.group(1).strip(" \t")
    bare = text.rstrip("#")
    if bare != text and (not bare or bare[-1] in " \t"):
        text = bare.rstrip(" \t")
    return text or None


def frontmatter(lines: list[str]) -> tuple[int, str | None]:
    """The number of frontmatter lines (0 if there is none) and its `id`."""
    if not lines or lines[0] != "---":
        return 0, None
    topic_id = None
    for i, line in enumerate(lines[1:], start=1):
        if line == "---":
            return i + 1, topic_id
        key, colon, val = line.strip().partition(":")
        if colon and key.strip() == "id":
            val = val.strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in "'\"":
                val = val[1:-1]
            topic_id = val
    return 0, None


def parse_doc(path_label: str, text: str) -> ParsedDoc:
    """Extract ```kova blocks and check the file-local rules: em dashes, hidden `# ` lines, headings, c.h blocks."""
    lines = text.splitlines()
    fm_len, topic_id = frontmatter(lines)
    doc = ParsedDoc(path_label, topic_id, set(), [], [], [], [])

    def fail(lineno: int, message: str, index: int = 0) -> None:
        doc.failures.append(Failure(path_label, lineno, index, message))

    slug_lines: dict[str, int] = {}
    fence_char = ""
    fence_len = 0
    fence_indent = 0
    fence_line = 0
    fence_kind = ""  # "kova", "bad-kova" (unsupported annotation), one of BESIDE_INFOS, or "" for any other fence
    fence_lines: list[str] = []
    kova_index = 0
    kova_expected_error: str | None = None
    kova_beside: tuple[str, str] | None = None
    kova_module: str | None = None
    last_kova: tuple[str, tuple[str, str] | None] | None = None  # the last plain ```kova block's code and file beside
    pending: tuple[int, str, str] | None = None  # (fence line, its words, text) for the next kova block

    for i in unwrap_md.continuations(text.split("\n")):
        fail(i + 1, "hard-wrapped prose: one line per paragraph or list item; "
                    "fix with tools/unwrap_md.py docs/")
    for lineno, line in enumerate(lines, start=1):
        if "\u2014" in line:
            fail(lineno, "em dash (\u2014) is forbidden in docs/")
        if lineno <= fm_len:
            continue
        doc.body.append((lineno, line))

        if fence_char:
            stripped = line.lstrip(" ")
            indent = len(line) - len(stripped)
            if indent <= 3 and stripped.startswith(fence_char * fence_len) and not stripped.lstrip(fence_char).strip(" \t"):
                content = "\n".join(fence_lines)
                if content and not content.endswith("\n"):
                    content += "\n"
                if fence_kind == "kova":
                    doc.blocks.append(CodeBlock(path_label, fence_line, kova_index, content,
                                                kova_expected_error, kova_beside, kova_module))
                    last_kova = (content, kova_beside) if kova_expected_error is None and kova_module is None else None
                elif fence_kind in BESIDE_INFOS:
                    if pending:
                        fail(pending[0], f"```{pending[1]} block is followed by another one "
                                                  "instead of a ```kova block")
                    pending = (fence_line, fence_kind, content)
                fence_char = ""
                fence_kind = ""
                fence_lines = []
                continue
            if fence_kind.endswith("kova") and (line.lstrip(" \t").startswith("# ") or line.strip() == "#"):
                fail(lineno, "hidden `# ` line is forbidden in kova code blocks", kova_index)
            fence_lines.append(line[min(fence_indent, indent):])
            continue

        m = FENCE_OPEN.match(line)
        if m and not (m.group(1)[0] == "`" and "`" in m.group(2)):
            marker = m.group(1)
            fence_char = marker[0]
            fence_len = len(marker)
            fence_indent = m.start(1)
            fence_line = lineno
            info = m.group(2).strip()
            fence_kind = ""
            if info in BESIDE_INFOS:
                fence_kind = info
            elif info.split(maxsplit=1)[:1] == ["kova"]:
                kova_index += 1
                kova_beside = (BESIDE_INFOS[pending[1]], pending[2]) if pending else None
                pending = None
                kova_expected_error = None
                kova_module = None
                if info == "kova":
                    fence_kind = "kova"
                elif info == "kova test":
                    fence_kind = "kova"
                    if last_kova is None:
                        fail(lineno, "a ```kova test block follows the ```kova block whose tests it holds", kova_index)
                    else:
                        kova_module, beside = last_kova
                        kova_beside = kova_beside or beside
                elif err_m := ERROR_ANNOTATION.fullmatch(info):
                    fence_kind = "kova"
                    kova_expected_error = err_m.group(1)
                else:
                    fence_kind = "bad-kova"
                    fail(lineno, f"unsupported kova fence annotation `{info}` "
                                 "(expected `kova`, `kova test` or `kova error[<code>]`)", kova_index)
            continue

        doc.prose.append((lineno, line))
        for word in LEND_WORD.findall(line):
            fail(lineno, f"`{word}`: the word is `borrow`; never lend or loan")
        heading = heading_text(line)
        if heading is None:
            continue
        slug = slugify(heading)
        problems = []
        if any(ch in heading for ch in "`()"):
            problems.append("the heading has backticks or parentheses")
        if len(slug) > MAX_SLUG_LEN:
            problems.append(f"{len(slug)} characters (max {MAX_SLUG_LEN})")
        if slug in slug_lines:
            problems.append(f"repeats the heading on line {slug_lines[slug]}")
        else:
            slug_lines[slug] = lineno
        if problems:
            fail(lineno, f"section slug `{slug}`: " + "; ".join(problems))

    if fence_char:
        fail(fence_line, "unclosed fenced code block", kova_index if fence_kind.endswith("kova") else 0)
    if pending:
        fail(pending[0], f"```{pending[1]} block is not followed by a ```kova block")
    doc.slugs = set(slug_lines)
    return doc


def build_index(root: Path, docs: list[ParsedDoc]) -> DocIndex:
    """Topic ids and slugs from `docs`, diagnostic codes from src/ outside its tests, std module names."""
    codes: set[str] = set()
    for path in (root / "src").rglob("*.kova"):
        if not path.name.endswith(".test.kova"):
            codes.update(m[1] or m[2] for m in CODE_LITERAL.finditer(path.read_text(encoding="utf-8")))
    std = root / "lib/std"
    modules = {"std"}
    if std.is_dir():
        modules.update(p.stem for p in std.iterdir() if p.is_dir() or p.suffix == ".kova")
    return DocIndex(
        topics={d.topic_id: frozenset(d.slugs) for d in docs if d.topic_id},
        codes=frozenset(codes),
        modules=frozenset(modules),
    )


def check_references(doc: ParsedDoc, index: DocIndex) -> list[Failure]:
    """`kova doc` targets and backticked `topic#section` resolve; backticked kebab-case words name a topic or code."""
    failures: list[Failure] = []

    def resolve(lineno: int, ref: str, topic: str, section: str) -> None:
        slugs = index.topics.get(topic)
        if slugs is None:
            failures.append(Failure(doc.file, lineno, 0, f"`{ref}`: no docs topic `{topic}`"))
        elif section not in slugs:
            failures.append(Failure(doc.file, lineno, 0, f"`{ref}`: topic `{topic}` has no section `{section}`"))

    for lineno, line in doc.body:
        for m in DOC_COMMAND.finditer(line):
            target = m.group(1).rstrip(".,;:)]")
            topic, hash_, section = target.partition("#")
            if not TOPIC_ID.fullmatch(topic):
                continue  # `kova doc fs::File`, `kova doc --list`, `kova doc <topic>`, ...
            if hash_:
                resolve(lineno, f"kova doc {target}", topic, section)
            elif topic not in index.topics and topic not in index.modules:
                failures.append(Failure(doc.file, lineno, 0,
                                        f"`kova doc {target}`: no docs topic or std module `{target}`"))
    for lineno, line in doc.prose:
        for m in CODE_SPAN.finditer(line):
            span = m.group(2).strip()
            topic, hash_, section = span.partition("#")
            if hash_ and topic in index.topics:
                resolve(lineno, span, topic, section)
            elif KEBAB.fullmatch(span) and not (span in index.topics or span in index.codes
                                                or span in NOT_DIAGNOSTIC_CODES):
                failures.append(Failure(doc.file, lineno, 0, f"`{span}` is neither a docs topic id nor a "
                                                             "diagnostic code in src/"))
    return failures


def runs_here(kova: Path) -> bool:
    """Whether `kova` makes code for this machine, so a block's tests or `main` run here."""
    return target_cases.host_target() in built_targets(kova)


def check_block(kova: Path, block: CodeBlock, case_dir: Path, env: dict[str, str], *,
                partial_target: bool = False, runs: bool = True) -> Failure | None:
    """Release-check a snippet, then, with `runs`, run its tests or main if it should pass. With `partial_target`, a
    refusal at a limit of the host target's code is a Failure marked `not_yet`."""
    def fail(message: str, not_yet: bool = False) -> Failure:
        return Failure(block.file, block.line, block.index, message, not_yet)

    case_dir.mkdir(parents=True)
    has_test = bool(TEST_DECL.search(block.code)) or block.module is not None
    filename = "example.test.kova" if has_test else "example.kova"
    manifest, flags = 'name = "example"\nversion = "0.1.0"\n', ["--release"]
    if PAGE_IMPORT.search(block.code):
        manifest += 'targets = ["browser-wasm"]\n'
        flags.append("--target=browser-wasm")
        runs = False
    (case_dir / "kova.toml").write_text(manifest, encoding="utf-8")
    (case_dir / "src").mkdir()
    if block.module is not None:
        (case_dir / "src" / "example.kova").write_text(block.module, encoding="utf-8")
    (case_dir / "src" / filename).write_text(block.code, encoding="utf-8")
    if block.beside is not None:
        name, text = block.beside
        (case_dir / name).write_text(text, encoding="utf-8")

    commands = ["check"]
    if runs and block.expected_error is None:
        if has_test:
            commands.append("test")
        elif MAIN_DECL.search(block.code):
            commands.append("run")
    for subcmd in commands:
        try:
            proc = subprocess.run(
                [str(kova), subcmd, *flags],
                cwd=case_dir,
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                encoding="utf-8",
                errors="replace",
                timeout=60,
            )
        except subprocess.TimeoutExpired:
            return fail(f"`kova {subcmd} --release` timed out after 60s")
        except OSError as exc:
            return fail(f"could not run `kova {subcmd} --release`: {exc}")

        output = proc.stdout.strip()
        detail = f"\n{output}" if output else ""
        if block.expected_error is not None:
            want = f"error[{block.expected_error}]"
            if proc.returncode == 0:
                return fail(f"expected `{want}`, but `kova check --release` passed")
            if proc.returncode != 1 or block.expected_error not in diagnostic_codes(output, "error"):
                return fail(f"expected `{want}` (exit {proc.returncode}), got:{detail}")
        elif proc.returncode != 0:
            if partial_target and (limit := target_refusal(proc.returncode, output)):
                return fail(f"`kova {subcmd} --release`: {limit}", not_yet=True)
            return fail(f"`kova {subcmd} --release` failed (exit {proc.returncode}){detail}")
        elif subcmd == "check" and diagnostic_codes(output):
            return fail(f"`kova check --release` emitted diagnostics despite exiting 0:{detail}")
    return None


def collect_markdown_files(paths: list[Path]) -> list[Path]:
    files: list[Path] = []
    for p in paths:
        if p.is_dir():
            files.extend(sorted(p.glob("*.md")))
        elif p.is_file():
            files.append(p)
        else:
            raise FileNotFoundError(f"path not found: {p}")
    return files


def load_doc(path: Path, root: Path) -> ParsedDoc:
    try:
        label = path.resolve().relative_to(root.resolve()).as_posix()
    except ValueError:
        label = str(path)
    try:
        text = path.read_text(encoding="utf-8")
    except UnicodeDecodeError as exc:
        raise ValueError(f"{label}: invalid UTF-8: {exc}") from exc
    return parse_doc(label, text)


def verify_docs(kova: Path, paths: list[Path], *, jobs: int = 4, root: Path = ROOT,
                partial_target: bool | None = None, runs: bool | None = None
                ) -> tuple[int, int, list[Failure], list[Failure]]:
    """The files and blocks checked, the failures and the blocks not yet built (`check_block`). `partial_target`
    defaults to whether the host's target is partial, `runs` to whether `kova` makes code for it (`runs_here`)."""
    if partial_target is None:
        partial_target = target_cases.partial(target_cases.host_target())
    if runs is None:
        runs = runs_here(kova)
    files = collect_markdown_files(paths)
    if not files:
        raise FileNotFoundError("no Markdown files found")
    kova = kova.resolve()
    docs = [load_doc(path, root) for path in files]
    # Index every docs/ topic, not just the checked files, so per-file runs still resolve links into other topics.
    checked = {path.resolve() for path in files}
    others = [load_doc(path, root) for path in sorted((root / "docs").glob("*.md")) if path.resolve() not in checked]
    index = build_index(root, others + docs)
    all_blocks: list[CodeBlock] = []
    failures: list[Failure] = []
    for doc in docs:
        all_blocks.extend(doc.blocks)
        failures.extend(doc.failures)
        failures.extend(check_references(doc, index))

    env = dict(os.environ, KOVA_TEST_FRESH='1')
    env.setdefault("NO_COLOR", "1")

    with tempfile.TemporaryDirectory(prefix="kova-check-docs-", dir="/var/tmp") as tmp:
        scratch = Path(tmp)
        if not env.get("XDG_CACHE_HOME") and not env.get("HOME"):
            env["XDG_CACHE_HOME"] = str(scratch / "cache")

        def run_one(item: tuple[int, CodeBlock]) -> Failure | None:
            idx, blk = item
            return check_block(kova, blk, scratch / f"block_{idx}", env, partial_target=partial_target, runs=runs)

        worker_count = max(1, min(jobs, len(all_blocks))) if all_blocks else 1
        with ThreadPoolExecutor(max_workers=worker_count) as pool:
            for res in pool.map(run_one, enumerate(all_blocks)):
                if res is not None:
                    failures.append(res)

    failures.sort(key=lambda f: (f.file, f.line, f.index))
    return len(files), len(all_blocks), [f for f in failures if not f.not_yet], [f for f in failures if f.not_yet]


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kova", type=Path, help="path to the kova binary")
    parser.add_argument("paths", nargs="*", type=Path, help="docs directories or markdown files (default: docs/)")
    parser.add_argument("--jobs", type=int, default=min(6, os.cpu_count() or 1), help="parallel workers")
    args = parser.parse_args(argv)

    kova = args.kova.resolve()
    if not kova.is_file() or not os.access(kova, os.X_OK):
        print(f"check_docs: not an executable file: {kova}", file=sys.stderr)
        return 2
    if args.jobs < 1:
        parser.error("--jobs must be positive")

    targets = args.paths if args.paths else [ROOT / "docs"]
    runs = runs_here(kova)
    try:
        n_files, n_blocks, failures, not_yet = verify_docs(kova, targets, jobs=args.jobs, runs=runs)
    except (OSError, ValueError) as exc:
        print(f"check_docs: {exc}", file=sys.stderr)
        return 2

    for f in failures:
        print(f"FAIL {f.format()}", file=sys.stderr)
    host = target_cases.host_target()
    partial = f", {len(not_yet)} not yet on {host}" if target_cases.partial(host) else ""
    if not runs:
        partial = f"; only checked, as kova runs no program on {host} yet"
    print(f"check_docs: {n_files} files, {n_blocks} blocks checked, {len(failures)} failed{partial}")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
