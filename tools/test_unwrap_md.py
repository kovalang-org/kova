"""Run from tools with python3 -m unittest test_unwrap_md."""

import contextlib
import io
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

import unwrap_md


def squeeze(text: str) -> str:
    return "".join(text.split())


class UnwrapTest(unittest.TestCase):
    def assertUnwraps(self, before: str, after: str):
        got = unwrap_md.unwrap(before)
        self.assertEqual(got, after)
        self.assertEqual(squeeze(got), squeeze(before))
        self.assertEqual(unwrap_md.unwrap(got), got, "not idempotent")
        self.assertEqual(unwrap_md.continuations(got.split("\n")), [])

    def assertUntouched(self, text: str):
        self.assertUnwraps(text, text)

    def test_joins_paragraphs_and_list_items(self):
        self.assertUnwraps(
            "One\n  two\nthree.\n\n- item\n  goes on\n  1. nested\n     more\n- next\n",
            "One two three.\n\n- item goes on\n  1. nested more\n- next\n")

    def test_paragraph_after_blank_in_list_item(self):
        self.assertUnwraps("1. a\n\n   b\n   c\n", "1. a\n\n   b c\n")

    def test_lazy_continuation_joins_its_item(self):
        self.assertUnwraps("- a\nb\n", "- a b\n")

    def test_trailing_newline_state_is_kept(self):
        self.assertUnwraps("a\nb", "a b")
        self.assertUnwraps("a\nb\n\n", "a b\n\n")

    def test_fenced_code_any_length_and_char(self):
        self.assertUntouched("````md\n```\nnot\nprose\n```\n````\n~~~\na\nb\n~~~\n")
        self.assertUnwraps("```\na\nb\n```\nc\nd\n", "```\na\nb\n```\nc d\n")

    def test_inline_code_at_line_start_is_not_a_fence(self):
        self.assertUnwraps("a\n```x``` b\nc\n", "a ```x``` b c\n")

    def test_frontmatter(self):
        self.assertUnwraps("---\nid: x\ntitle: y\n---\n\na\nb\n", "---\nid: x\ntitle: y\n---\n\na b\n")

    def test_headings_setext_and_breaks(self):
        self.assertUntouched("# H\ntext\n\nTitle\nmore\n=====\nx\n\na\n---\nb\n\n***\nc\n")

    def test_tables_quotes_html_and_definitions(self):
        self.assertUntouched("| a | b |\n|---|---|\n| 1 | 2 |\n")
        self.assertUntouched("a | b\n--|--\n1 | 2\nmore\n")
        self.assertUntouched("> q\n> r\nlazy\n")
        self.assertUntouched("<div>\nx\ny\n</div>\n")
        self.assertUntouched("[x]: https://example.com\n  'title'\n")

    def test_comments(self):
        self.assertUnwraps("<!-- note -->\na\nb\n", "<!-- note -->\na b\n")
        self.assertUntouched("<!--\na\n\nb\n-->\n")

    def test_inline_html_mid_paragraph_stays_on_its_line(self):
        self.assertUnwraps("a\nb\n<T> c\nd\ne\n", "a b\n<T> c\nd e\n")

    def test_indented_code(self):
        self.assertUntouched("a\n\n    code\n    more\n\n    still\nb\n")
        self.assertUnwraps("a\n\n    x\n    y\nb\nc\n", "a\n\n    x\n    y\nb c\n")
        self.assertUnwraps("- a\n\n    b\n    c\n", "- a\n\n    b c\n")
        self.assertUntouched("- a\n\n      code\n      more\n")

    def test_hard_breaks(self):
        self.assertUnwraps("a  \nb\nc\\\nd\n", "a  \nb c\\\nd\n")

    def test_list_starts_never_join(self):
        self.assertUntouched("a\n- b\n* c\n+ d\n1. e\n2) f\n")

    def test_question_format(self):
        self.assertUnwraps(
            "- **A: x** (recommended) \u2014 one\n  line\n  + pro\n  \u2212 con\n"
            "Why A: because\nit is.\nEvidence: none.\nConfidence: high;\nsure.\nEasiest to reverse: A.\n",
            "- **A: x** (recommended) \u2014 one line\n  + pro\n  \u2212 con\n"
            "Why A: because it is.\nEvidence: none.\nConfidence: high; sure.\nEasiest to reverse: A.\n")

    def test_check_and_rewrite_cli(self):
        with TemporaryDirectory(prefix="kova-unwrap-test-", dir="/var/tmp") as tmp:
            root = Path(tmp)
            (root / "sub").mkdir()
            wrapped = root / "sub/a.md"
            wrapped.write_text("x\ny\nz\n", encoding="utf-8")
            (root / "b.md").write_text("fine\n", encoding="utf-8")
            (root / "c.txt").write_text("x\ny\n", encoding="utf-8")
            out = io.StringIO()
            with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
                self.assertEqual(unwrap_md.main(["--check", str(root)]), 1)
            self.assertEqual(out.getvalue().splitlines(),
                             [f"{wrapped}:2: hard-wrapped prose", f"{wrapped}:3: hard-wrapped prose"])
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(unwrap_md.main([str(root)]), 0)
                self.assertEqual(wrapped.read_text(encoding="utf-8"), "x y z\n")
                self.assertEqual((root / "c.txt").read_text(encoding="utf-8"), "x\ny\n")
                self.assertEqual(unwrap_md.main(["--check", str(root)]), 0)


if __name__ == "__main__":
    unittest.main()
