"""Run from tools with python3 -m unittest test_doc_links."""

from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest

import doc_links


class DocLinksTest(unittest.TestCase):
    def setUp(self):
        fixture = TemporaryDirectory(prefix="kova-doc-links-", dir="/var/tmp")
        self.root = Path(fixture.name)
        self.addCleanup(fixture.cleanup)
        self.addCleanup(doc_links.markdown.cache_clear)
        self.addCleanup(doc_links.anchors.cache_clear)

    def write(self, name, contents):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents, encoding="utf-8")
        return path

    def findings(self, text):
        doc = self.write("design/test.md", text)
        return list(doc_links.findings(self.root, doc))

    def test_samples_need_complete_fenced_copies(self):
        report = Path("tests/cases/tooling/report/report.kova")
        self.write(report, "table\n")
        self.write("tests/cases/concurrency/spawn_borrows_gallery/src/gallery.kova", "fetch\n")
        doc = self.write("design/samples.md", "```rust\nfetch\n```\n\n````rust\ntable\n```\n")
        self.assertEqual(list(doc_links.findings(self.root, doc)),
                         [(1, "expected a fenced copy of", report)])

    def test_links_and_anchors(self):
        self.write("design/target (a(b)).md", "# `Vec<T>` &amp; [details](page.md)\n"
                   "# `Vec<T>` &amp; [details](page.md)\n<a name='manual'></a>\n")
        self.write("src/native/new+impl.zig", "one\ntwo\n")
        self.write("lib/native/new+impl.zig", "one\ntwo\n")
        self.write("src/checker/new.kova", "one\n")
        self.assertEqual(self.findings(
            "# _Self_\n\n"
            "[self](#self), [label [with [brackets]]](target%20(a(b)).md#vect--details-1)\n"
            "![image](<target (a(b)).md> \"title\"), [tag](<target (a(b)).md#manual>)\n"
            "[wrapped](\n  ../src/native/new+impl.zig#L1-L2 \"with range\")\n\n"
            "[ref]:\n  <target (a(b)).md#manual>\n\n"
            "`lib/native/new+impl.zig`, `checker/new.kova:1`, `checker/new.kova`, `src/checker/new.kova`,\n"
            "`../lib/native/new+impl.zig`, `./a-user-filename`\n"
            "[outside](https://invalid.example/missing.md#anything) and [mail](mailto:no@example.com)\n"
        ), [])

    def test_missing_targets_and_lookalike_anchors(self):
        self.write("design/target.md", "# Existing\n<a data-id='fake'></a> `<a id='example'></a>`\n")
        self.write("src/native/new.zig", "one\ntwo\n")
        self.assertEqual(self.findings(
            "[nested [with [brackets]]](absent(a(b)).md)\n"
            "[bad anchor](target.md#typo)\n"
            "[fake anchor](target.md#fake) [code anchor](target.md#example)\n"
            "[missing parent](absent/../target.md) [not a directory](target.md/)\n"
            "`native/old+impl.zig` and `../lib/deleted.zig`, `tests/cases/SUBJECT/NAME` but `tests/SUBJECT_x/gone/`\n"
            "[lines](../src/native/new.zig#L2-L3)\n\n"
            "[def]:\n  missing.md\n\n"
            "<a href='target.md#missing'>HTML link</a>\n"
        ), [
            (1, "missing path", "absent(a(b)).md"),
            (2, "missing anchor", "target.md#typo"),
            (3, "missing anchor", "target.md#fake"),
            (3, "missing anchor", "target.md#example"),
            (4, "missing path", "absent/../target.md"),
            (4, "missing path", "target.md/"),
            (5, "missing path", "native/old+impl.zig"),
            (5, "missing path", "../lib/deleted.zig"),
            (5, "missing path", "tests/SUBJECT_x/gone/"),
            (6, "missing anchor", "../src/native/new.zig#L2-L3"),
            (8, "missing path", "missing.md"),
            (11, "missing anchor", "target.md#missing"),
        ])

    def test_history_and_fences_do_not_swallow_live_links(self):
        self.assertEqual(self.findings(
            "## Rejected and deferred\n"
            "[old](old.md)\n"
            "### Nested\n"
            "`emit/old.zig`\n"
            "##\n"
            "```md\n"
            "<!-- an unclosed comment inside a code sample\n"
            "[example](not-a-link.md)\n"
            "```\n"
            "<!-- [comment](not-a-link.md) -->\n"
            "``[code](not-a-link.md)``\n"
            "[live](#gone)\n"
            "## Why we rejected an idea\n"
            "`lib/live-but-gone.zig`\n"
        ), [(12, "missing anchor", "#gone"), (14, "missing path", "lib/live-but-gone.zig")])

    def test_a_package_path_is_the_readers_in_the_language_docs_alone(self):
        text = "`src/gone.kova` and `cmd/gone/`\n"
        self.assertEqual(self.findings(text), [])
        doc = self.write("design/compiler/test.md", text)
        self.assertEqual(list(doc_links.findings(self.root, doc)),
                         [(1, "missing path", "src/gone.kova"), (1, "missing path", "cmd/gone/")])

    def test_revision_pin_in_first_paragraph_after_setext_title(self):
        self.assertEqual(self.findings(
            "Past\nmeasurements\n============\n"
            "Use the compiler at `1234567`.\n\n"
            "[old](gone.md)\n"
        ), [])

    def test_incidental_hash_and_later_pin_do_not_skip_file(self):
        self.assertEqual(self.findings(
            "# Current\n\n"
            "Example checksum: `123456789abcdef0123456789abcdef012345678`.\n\n"
            "Historical measurements use commit `1234567`.\n\n"
            "[live](gone.md)\n"
        ), [(7, "missing path", "gone.md")])

    def test_cli_reports_failing_documents_and_exits_nonzero(self):
        script = self.root / "tools/doc_links.py"
        script.parent.mkdir(parents=True)
        shutil.copyfile(doc_links.__file__, script)
        self.write("design/README.md", "# Brief\n")
        self.write("docs/cli.md", "---\nid: cli\n---\n\n# CLI\n\n"
                   "[broken](missing.md#section) [good](README.md#existing)\n")
        self.write("docs/README.md", "## Existing\n\n[broken](cli.md#gone)\n")
        self.write("bench/example/README.md", "# Example\n\n[broken](#gone)\n")
        self.write("tests/cases/note.md", "`tests/cases/programs/deleted`\n")
        self.write("local/README.md", "[broken](#untracked)\n")
        self.write("bench/example/local/README.md", "[broken](#also-untracked)\n")
        subprocess.run(["git", "init", "-q"], cwd=self.root, check=True)
        subprocess.run(["git", "add", "docs/README.md", "bench/example/README.md"], cwd=self.root, check=True)
        result = subprocess.run([sys.executable, script, "--check"], cwd=script.parent,
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr, "docs/README.md:3: missing anchor: cli.md#gone\n"
                         "docs/cli.md:7: missing path: missing.md#section\n"
                         "tests/cases/note.md:1: missing path: tests/cases/programs/deleted\n"
                         "bench/example/README.md:3: missing anchor: #gone\n"
                         "doc links: 4 broken reference(s)\n")


if __name__ == "__main__":
    unittest.main()
