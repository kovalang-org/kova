"""Run from tools with python3 -m unittest test_check_docs."""

from pathlib import Path
import stat
from tempfile import TemporaryDirectory
import unittest

import check_docs


class CheckDocsFixture(unittest.TestCase):
    def setUp(self):
        fixture = TemporaryDirectory(prefix="kova-check-docs-test-", dir="/var/tmp")
        self.root = Path(fixture.name)
        self.addCleanup(fixture.cleanup)

    def write(self, rel: str, content: str) -> Path:
        path = self.root / rel
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        return path


class CheckDocsTest(CheckDocsFixture):
    def make_fake_kova(self, body: str, builds_here: bool = True) -> Path:
        """A `kova` running `body`, whose `build --help` lists this machine's target with `builds_here`, as
        `kova` does when it makes code for it, and another target either way."""
        rows = [check_docs.target_cases.host_target()] if builds_here else []
        usage = "".join(f"    {t: <21}programs\\n" for t in [*rows, "linux-other"])
        script = self.write("bin/kova", "#!/usr/bin/env python3\nimport sys\n"
                                        f"if sys.argv[1:] == ['build', '--help']: print('{usage}', end=''); sys.exit(0)\n"
                                        + body)
        script.chmod(script.stat().st_mode | stat.S_IXUSR)
        return script

    def test_parse_catches_em_dash_hidden_lines_and_bad_annotation(self):
        md = (
            "---\n"
            "id: sample\n"
            "---\n"
            "\n"
            "Prose with an em dash \u2014 forbidden.\n"
            "\n"
            "```kova\n"
            "# fn hidden() {}\n"
            "pub struct Ok {\n"
            "    pub x: u32 #key(\"x\"),\n"
            "}\n"
            "```\n"
            "\n"
            "```kova ignore\n"
            "pub fn nope() {}\n"
            "```\n"
        )
        doc = check_docs.parse_doc("docs/sample.md", md)
        self.assertEqual(doc.topic_id, "sample")
        self.assertEqual(len(doc.blocks), 1)
        self.assertEqual(doc.blocks[0].line, 7)
        self.assertEqual(doc.blocks[0].index, 1)
        formatted = [f.format() for f in doc.failures]
        self.assertEqual(formatted, [
            "docs/sample.md:5: em dash (\u2014) is forbidden in docs/",
            "docs/sample.md:8 (block #1): hidden `# ` line is forbidden in kova code blocks",
            "docs/sample.md:14 (block #2): unsupported kova fence annotation `kova ignore` "
            "(expected `kova`, `kova test` or `kova error[<code>]`)",
        ])

    def test_prose_is_unwrapped_and_says_borrow(self):
        md = (
            "---\n"
            "id: sample\n"
            "---\n"
            "A call lends its argument;\n"
            "the caller gets the Loan back.\n"
            "\n"
            "- a list item that borrows,\n"
            "  wrapped\n"
            "```kova\n"
            "let lent = 1  // code may say lend\n"
            "```\n"
            "Lender and blend are other words.\n"
        )
        doc = check_docs.parse_doc("docs/sample.md", md)
        hint = "hard-wrapped prose: one line per paragraph or list item; fix with tools/unwrap_md.py docs/"
        self.assertEqual(sorted(f.format() for f in doc.failures), [
            "docs/sample.md:4: `lends`: the word is `borrow`; never lend or loan",
            "docs/sample.md:5: `Loan`: the word is `borrow`; never lend or loan",
            f"docs/sample.md:5: {hint}",
            f"docs/sample.md:8: {hint}",
        ])

    def test_headings_need_short_plain_unique_slugs(self):
        md = (
            "---\n"
            "id: sample\n"
            "---\n"
            "## Moves and `own`\n"
            "## (Sorting) ##\n"
            "## Binding and parameter modes\n"
            "## Sorting\n"
            "### Sub-headings (and `code`) are not sections\n"
            "```text\n"
            "## Sorting (inside a fence)\n"
            "```\n"
            "    ## Indented code, not a heading\n"
            "## Exactly twenty-four char\n"
        )
        doc = check_docs.parse_doc("docs/sample.md", md)
        self.assertEqual(doc.slugs, {
            "moves-and-own", "sorting", "binding-and-parameter-modes", "exactly-twenty-four-char",
        })
        self.assertEqual([f.format() for f in doc.failures], [
            "docs/sample.md:4: section slug `moves-and-own`: the heading has backticks or parentheses",
            "docs/sample.md:5: section slug `sorting`: the heading has backticks or parentheses",
            "docs/sample.md:6: section slug `binding-and-parameter-modes`: 27 characters (max 24)",
            "docs/sample.md:7: section slug `sorting`: repeats the heading on line 5",
        ])

    def test_references_resolve_against_every_docs_topic(self):
        self.write("lib/std/fs/fs.kova", "")
        self.write("lib/std/json.kova", "")
        self.write("docs/other.md", "---\nid: other-topic\n---\n## Intro\n## Panic tests\n")
        doc = self.write(
            "docs/main.md",
            "---\n"
            "id: main\n"
            "summary: kova doc commands in frontmatter are prose\n"
            "---\n"
            "## Start\n"
            "Good: `kova doc other-topic#panic-tests`, kova doc main#start. `other-topic#intro`, `kova doc other-topic`.\n\n"
            "Std: `kova doc fs`, `kova doc json`, `kova doc std`, `kova doc fs::FileReader`, `kova doc List.push`.\n\n"
            "Templates: `kova doc <topic>[#<section>]`, `kova doc --search`, `nope#x`, `List#len`.\n\n"
            "Broken: `kova doc other-topic#gone`, `kova doc missing#intro`, `kova doc nosuch`, `other-topic#Intro`.\n"
            "```sh\n"
            "kova doc main#nowhere\n"
            "```\n",
        )
        fake_kova = self.make_fake_kova("raise SystemExit('kova must not run for docs without kova blocks')\n")
        n_files, n_blocks, failures, _ = check_docs.verify_docs(fake_kova, [doc], root=self.root)
        self.assertEqual((n_files, n_blocks), (1, 0))
        self.assertEqual([f.format() for f in failures], [
            "docs/main.md:12: `kova doc other-topic#gone`: topic `other-topic` has no section `gone`",
            "docs/main.md:12: `kova doc missing#intro`: no docs topic `missing`",
            "docs/main.md:12: `kova doc nosuch`: no docs topic or std module `nosuch`",
            "docs/main.md:12: `other-topic#Intro`: topic `other-topic` has no section `Intro`",
            "docs/main.md:14: `kova doc main#nowhere`: topic `main` has no section `nowhere`",
        ])

    def test_backticked_kebab_words_must_be_topics_or_diagnostic_codes(self):
        self.write("compiler/src/checker/own.kova",
                   'self->report(x.start, "own-missing", "pass ownership")\n'
                   'let s: String = "a.kova:1:2: error[two-words-here]: ${message}"\n')
        self.write("compiler/src/checker/own.test.kova", 'let code: String = "made-up"\n')
        self.write("docs/other.md", "---\nid: control-flow\n---\n")
        doc = self.write(
            "docs/main.md",
            "---\n"
            "id: main\n"
            "---\n"
            "Codes: `own-missing`, ``two-words-here``, topic `control-flow`, single `word`, `not kebab-case`.\n"
            "| Unknown | `made-up` |\n"
            "```kova error[made-up]\n"
            "let in_code = `made-up-too`\n"
            "```\n",
        )
        fake_kova = self.make_fake_kova("print('example.kova:1:1: error[made-up]: fake')\nraise SystemExit(1)\n")
        n_files, n_blocks, failures, _ = check_docs.verify_docs(fake_kova, [doc], root=self.root)
        self.assertEqual((n_files, n_blocks), (1, 1))
        self.assertEqual([f.format() for f in failures], [
            "docs/main.md:5: `made-up` is neither a docs topic id nor a diagnostic code in compiler/src",
        ])

    def test_c_header_block_is_written_beside_the_next_kova_block(self):
        fake_kova = self.make_fake_kova(
            "import pathlib, sys\n"
            "code = pathlib.Path('src/example.kova').read_text()\n"
            "header = pathlib.Path('c.h')\n"
            "want = 'WITH_HEADER' in code\n"
            "if header.exists() != want: sys.exit(f'c.h present: {header.exists()}')\n"
            "if want and header.read_text() != '#define ANSWER 42\\n': sys.exit('wrong c.h')\n"
        )
        doc = self.write(
            "docs/c.md",
            "```c c.h\n#define ANSWER 42\n```\n\n"
            "Prose between the header and its example.\n\n"
            "```kova\n// WITH_HEADER\nimport c\n```\n"
            "```kova\n// no header here\n```\n"
            "```c c.h\n#define FIRST 1\n```\n"
            "```c c.h\n#define SECOND 2\n```\n"
            "```c\nint plain_c_is_not_a_header;\n```\n",
        )
        n_files, n_blocks, failures, _ = check_docs.verify_docs(fake_kova, [doc], root=self.root)
        self.assertEqual((n_files, n_blocks), (1, 2))
        self.assertEqual([f.format() for f in failures], [
            "docs/c.md:14: ```c c.h block is followed by another one instead of a ```kova block",
            "docs/c.md:17: ```c c.h block is not followed by a ```kova block",
        ])

    def test_kova_test_block_is_checked_beside_the_kova_block_before_it(self):
        fake_kova = self.make_fake_kova(
            "import pathlib, sys\n"
            "src = pathlib.Path('src')\n"
            "files = sorted(p.name for p in src.iterdir())\n"
            "test = pathlib.Path('src/example.test.kova')\n"
            "if test.exists() and 'orphan' not in test.read_text():\n"
            "    if files != ['example.kova', 'example.test.kova']: sys.exit(f'files: {files}')\n"
            "    if 'LIBRARY' not in (src / 'example.kova').read_text(): sys.exit('not the block before')\n"
            "    if pathlib.Path('c.h').read_text() != '#define ANSWER 42\\n': sys.exit('no c.h')\n"
            "if 'BROKEN' in (src / files[0]).read_text():\n"
            "    print('example.kova:1:1: error[syntax]: broken snippet')\n"
            "    sys.exit(1)\n"
        )
        doc = self.write(
            "docs/lib.md",
            "```c c.h\n#define ANSWER 42\n```\n"
            "```kova\n// LIBRARY\nimport c\n```\n\n"
            "Its tests:\n\n"
            "```kova test\ntest \"it\" {}\n```\n"
            "```kova error[syntax]\n// BROKEN\n```\n"
            "```kova test\ntest \"orphan\" {}\n```\n",
        )
        n_files, n_blocks, failures, _ = check_docs.verify_docs(fake_kova, [doc], root=self.root)
        self.assertEqual((n_files, n_blocks), (1, 4))
        self.assertEqual([f.format() for f in failures], [
            "docs/lib.md:17 (block #4): a ```kova test block follows the ```kova block whose tests it holds",
        ])

    def test_verify_catches_broken_block_wrong_error_code_and_em_dash(self):
        fake_kova = self.make_fake_kova(
            "import pathlib, sys\n"
            "subcmd, flag = sys.argv[1:]\n"
            "target = pathlib.Path('src')\n"
            "assert flag == '--release'\n"
            "files = sorted(p.name for p in target.iterdir())\n"
            "code = next(target.glob('*.kova')).read_text()\n"
            "if 'GOOD_TEST' in code:\n"
            "    assert subcmd in ('check', 'test') and 'example.test.kova' in files\n"
            "    if subcmd == 'check': pathlib.Path('verified').touch()\n"
            "    else: assert pathlib.Path('verified').is_file()\n"
            "    sys.exit(0)\n"
            "if 'GOOD_CHECK' in code:\n"
            "    assert subcmd == 'check' and files == ['example.kova']\n"
            "    sys.exit(0)\n"
            "if 'ERR_MOVED' in code:\n"
            "    print('example.kova:2:1: error[moved]: value already moved')\n"
            "    sys.exit(1)\n"
            "if 'BROKEN' in code:\n"
            "    print('example.kova:1:1: error[syntax]: broken snippet')\n"
            "    sys.exit(1)\n"
            "sys.exit(0)\n"
        )
        doc = self.write(
            "docs/demo.md",
            "# Demo\n\n"
            "Line with \u2014 em dash.\n\n"
            "```kova\n"
            "// GOOD_CHECK\n"
            "pub fn ok() {}\n"
            "```\n\n"
            "```kova\n"
            "// GOOD_TEST\n"
            "test \"works\" {}\n"
            "```\n\n"
            "```kova error[moved]\n"
            "// ERR_MOVED\n"
            "pub fn bad_move() {}\n"
            "```\n\n"
            "```kova\n"
            "// BROKEN\n"
            "pub fn oops(\n"
            "```\n\n"
            "```kova error[moved]\n"
            "// GOOD_CHECK (unexpectedly passes!)\n"
            "pub fn passes() {}\n"
            "```\n",
        )
        n_files, n_blocks, failures, _ = check_docs.verify_docs(fake_kova, [doc], jobs=2, root=self.root)
        self.assertEqual(n_files, 1)
        self.assertEqual(n_blocks, 5)
        self.assertEqual(len(failures), 3)
        self.assertEqual(failures[0].format(), "docs/demo.md:3: em dash (\u2014) is forbidden in docs/")
        self.assertIn("docs/demo.md:20 (block #4):", failures[1].format())
        self.assertIn("error[syntax]", failures[1].format())
        self.assertEqual(
            failures[2].format(),
            "docs/demo.md:25 (block #5): expected `error[moved]`, but `kova check --release` passed",
        )

    def test_compiler_verdicts_require_real_diagnostics_and_run_main(self):
        fake_kova = self.make_fake_kova(
            "import pathlib, sys\n"
            "code = pathlib.Path('src/example.kova').read_text()\n"
            "if 'wrong_code' in code:\n"
            "    print('example.kova:1:1: error[syntax]: not an error[moved] diagnostic')\n"
            "    sys.exit(1)\n"
            "if 'bad_warning' in code:\n"
            "    print('example.kova:1:1: warning[layout]: warning despite exit zero')\n"
            "if sys.argv[1] == 'run': sys.exit(9)\n"
        )
        doc = self.write(
            "docs/demo.md",
            "```kova error[moved]\nwrong_code\n```\n"
            "```kova\nbad_warning\n```\n"
            "  ```kova\n  pub fn main() {}\n  ```\n",
        )
        n_files, n_blocks, failures, _ = check_docs.verify_docs(fake_kova, [doc], root=self.root)
        self.assertEqual((n_files, n_blocks), (1, 3))
        self.assertEqual([f.index for f in failures], [1, 2, 3])
        self.assertIn("expected `error[moved]`", failures[0].message)
        self.assertIn("emitted diagnostics", failures[1].message)
        self.assertIn("`kova run --release` failed (exit 9)", failures[2].message)

    def test_blocks_only_check_where_kova_makes_no_code(self):
        body = "import sys\nsys.exit(9 if sys.argv[1] in ('run', 'test') else 0)\n"
        doc = self.write("docs/demo.md", "```kova\npub fn main() {}\n```\n```kova\ntest \"t\" {}\n```\n")
        self.assertFalse(check_docs.runs_here(self.make_fake_kova(body, builds_here=False)))
        _, n_blocks, failures, _ = check_docs.verify_docs(self.make_fake_kova(body, builds_here=False), [doc],
                                                          root=self.root)
        self.assertEqual((n_blocks, failures), (2, []))
        self.assertTrue(check_docs.runs_here(self.make_fake_kova(body)))
        _, _, failures, _ = check_docs.verify_docs(self.make_fake_kova(body), [doc], root=self.root)
        self.assertEqual([f.index for f in failures], [1, 2])

    def test_a_limit_of_a_partial_host_target_is_not_yet(self):
        fake_kova = self.make_fake_kova(
            "import pathlib, sys\n"
            "code = next(pathlib.Path('src').glob('*.kova')).read_text()\n"
            "if sys.argv[1] == 'check': sys.exit(0)\n"
            "if 'FLOAT' in code: print('error[not-supported]: `main` uses floats, which the compiler doesn\\'t build "
            "for linux-arm64 yet')\n"
            "else: print('src/example.kova:1:1: error[type-mismatch]: x')\n"
            "sys.exit(1)\n"
        )
        doc = self.write("docs/demo.md", "```kova\n// FLOAT\npub fn main() {}\n```\n"
                                         "```kova\n// OTHER\ntest \"t\" {}\n```\n")
        _, _, failures, not_yet = check_docs.verify_docs(fake_kova, [doc], root=self.root, partial_target=True)
        self.assertEqual([f.index for f in failures], [2])
        self.assertEqual([f.format() for f in not_yet], [
            "docs/demo.md:1 (block #1): `kova run --release`: error[not-supported]: `main` uses floats, which the "
            "compiler doesn't build for linux-arm64 yet",
        ])
        _, _, failures, not_yet = check_docs.verify_docs(fake_kova, [doc], root=self.root, partial_target=False)
        self.assertEqual(([f.index for f in failures], not_yet), ([1, 2], []))


if __name__ == "__main__":
    unittest.main()
