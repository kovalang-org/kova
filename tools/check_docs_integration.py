"""Exercise doc fixtures with the compiler supplied by `zig build check-docs`."""

import argparse
from pathlib import Path
import sys
import unittest

import check_docs
from test_check_docs import CheckDocsFixture


class RealKovaDocsTest(CheckDocsFixture):
    kova: Path

    def test_real_kova_catches_broken_block_and_em_dash(self):
        doc = self.write(
            "docs/broken.md",
            "---\n"
            "id: broken\n"
            "title: Broken\n"
            "section: language\n"
            "summary: Test\n"
            "---\n\n"
            "Bad punctuation \u2014 here.\n\n"
            "```kova\n"
            "pub fn valid() u32 {\n"
            "    return 1\n"
            "}\n"
            "```\n\n"
            "```kova error[moved]\n"
            "pub fn bad_move(s: own String) usize {\n"
            "    var xs = List<String>.new()\n"
            "    xs->push(own s)\n"
            "    return s.len()\n"
            "}\n"
            "```\n\n"
            "```kova\n"
            "pub fn broken() u32 {\n"
            "    return \"not a number\"\n"
            "}\n"
            "```\n",
        )
        n_files, n_blocks, failures, _ = check_docs.verify_docs(self.kova, [doc], jobs=2, root=self.root)
        self.assertEqual((n_files, n_blocks), (1, 3))
        self.assertEqual(len(failures), 2)
        self.assertIn("docs/broken.md:8: em dash", failures[0].format())
        self.assertIn("docs/broken.md:24 (block #3):", failures[1].format())

    def test_real_kova_imports_c_header_block(self):
        kova_block = "```kova\nimport c\n\npub fn answer() i32 {\n    return c::ANSWER\n}\n```\n"
        doc = self.write("docs/c.md", "```c c.h\n#define ANSWER 42\n```\n" + kova_block + kova_block)
        n_files, n_blocks, failures, _ = check_docs.verify_docs(self.kova, [doc], jobs=2, root=self.root)
        self.assertEqual((n_files, n_blocks), (1, 2))
        self.assertEqual(len(failures), 1)
        self.assertIn("docs/c.md:11 (block #2):", failures[0].format())
        self.assertIn("error[c-header-missing]", failures[0].format())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("kova", type=Path, help="path to the compiler built for these tests")
    RealKovaDocsTest.kova = parser.parse_args().kova
    unittest.main(argv=sys.argv[:1], verbosity=2)
