"""Run from tools with python3 -m unittest test_c_abi_tables."""

import os
import shutil
import unittest

import c_abi_tables


@unittest.skipIf(shutil.which('zig') is None, 'needs zig on PATH')
class TablesTest(unittest.TestCase):
    def test_tables_are_what_clang_does_now(self):
        for conv in c_abi_tables.TARGETS:
            path = os.path.join(c_abi_tables.TABLES, f'{conv}.txt')
            with open(path) as f:
                self.assertEqual(f.read(), c_abi_tables.table(conv), f'{conv}: rerun tools/c_abi_tables.py')

    def test_layout_follows_c(self):
        size, align, leaves = c_abi_tables.layout(c_abi_tables.S('i8', c_abi_tables.Al(16, 'i32'), 'f64'))
        self.assertEqual((size, align, leaves), (32, 16, [(0, 'i', 1), (16, 'i', 4), (24, 'f', 8)]))
        self.assertEqual(c_abi_tables.natural(c_abi_tables.S('i64', align=16)), 8)


if __name__ == '__main__':
    unittest.main()
