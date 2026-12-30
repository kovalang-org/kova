"""Run from tools with python3 -m unittest test_c_abi_tables."""

import os
import unittest

import c_abi_tables


class TablesTest(unittest.TestCase):
    def test_tables_are_what_clang_does_now(self):
        for conv in c_abi_tables.TARGETS:
            path = os.path.join(c_abi_tables.TABLES, f'{conv}.txt')
            with open(path) as f:
                self.assertEqual(f.read(), c_abi_tables.table(conv), f'{conv}: rerun tools/c_abi_tables.py')

    def test_ios_uses_the_apple_arm64_calling_convention(self):
        with open(os.path.join(c_abi_tables.TABLES, 'apple_arm64.txt')) as f:
            expected = f.read()
        for triple in ('arm64-apple-ios17.4', 'arm64-apple-ios17.4-simulator'):
            with self.subTest(triple=triple):
                self.assertEqual(expected, c_abi_tables.table('apple_arm64', triple=triple))

    def test_a_bit_field_move_of_whole_bytes_is_followed(self):
        # Clang 18 and 19 write this for `lsr w10, w0, #16`, and later ones don't.
        m = c_abi_tables.arm_machine()
        c_abi_tables.step_arm(m, 'ubfx x10, x0, #16, #16')
        self.assertEqual(m.regs['x10'], [('in', 'x0', 2), ('in', 'x0', 3)] + [('k', 0)] * 6)
        c_abi_tables.step_arm(m, 'ubfx w10, w0, #3, #8')
        self.assertEqual(m.regs['x10'], [None] * 8)

    def test_layout_follows_c(self):
        size, align, leaves = c_abi_tables.layout(c_abi_tables.S('i8', c_abi_tables.Al(16, 'i32'), 'f64'))
        self.assertEqual((size, align, leaves), (32, 16, [(0, 'i', 1), (16, 'i', 4), (24, 'f', 8)]))
        self.assertEqual(c_abi_tables.natural(c_abi_tables.S('i64', align=16)), 8)


if __name__ == '__main__':
    unittest.main()
