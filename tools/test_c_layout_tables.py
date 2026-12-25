"""Run from tools with python3 -m unittest test_c_layout_tables."""

import contextlib
import io
import sys
import unittest
from unittest import mock

import c_layout_tables


class TablesTest(unittest.TestCase):
    def test_tables_are_what_clang_does_now(self):
        with mock.patch.object(sys, 'argv', ['c_layout_tables.py', '--check']), contextlib.redirect_stdout(io.StringIO()):
            c_layout_tables.main()

    def test_an_attribute_after_the_fields_counts(self):
        flags = c_layout_tables.TARGETS['windows-x86_64']
        text = ['struct a { char x; int y; } __attribute__((packed));', 'enum e { LOW = -1, HIGH = 1 };']
        self.assertEqual(c_layout_tables.rows('clang', flags, [], text),
                         ['struct a 5 1: 0 8', 'enum e 4 signed', 'LOW -1', 'HIGH 1'])


if __name__ == '__main__':
    unittest.main()
