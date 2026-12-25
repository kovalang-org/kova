import unittest

from std_c_names import closures, strays


class Modules(unittest.TestCase):
    def test_every_c_file_and_header_is_in_a_module(self):
        files = ['once.h', 'a.S', 'x/c.h', 'x/deep/table.inc', 'x/y/c.h', 'x/y/z.c', 'xy/z.c', 'list.kova', 'kova.toml']
        self.assertEqual(strays(['x', 'x/y'], files, ['x/y/z.c']), ['a.S', 'once.h', 'xy/z.c'])
        # Without its `c.h` a directory is no module, and what it held is in none.
        self.assertEqual(strays(['x/y'], ['x/deep/table.inc', 'x/y/z.c'], []), ['x/deep/table.inc'])
        # A source the manifest names is in a module, whatever its ending and whether or not it is there.
        self.assertEqual(strays(['x'], [], ['x/a.c', 'gone/b.c', 'c.s']), ['c.s', 'gone/b.c'])


class SourceClosures(unittest.TestCase):
    def test_keeps_all_providers_and_transitive_references_across_targets(self):
        objects = {
            'entry.c': ({'kova_x_b', 'kova_x_a'}, {'dispatch', 'memcpy'}),
            'native.S': ({'dispatch'}, set()),
            'portable.c': ({'dispatch'}, {'helper'}),
            'helper.c': ({'helper'}, {'dispatch'}),
            'other.c': ({'kova_x_other'}, set()),
        }
        expected = ['# reach kova_x_a kova_x_b : entry.c helper.c native.S portable.c',
                    '# reach kova_x_other : other.c']
        self.assertEqual(list(closures('x', objects)), expected)
        self.assertEqual(list(closures('x', dict(reversed(objects.items())))), expected)

    def test_no_subset_for_unresolved_internal_or_complete_module(self):
        objects = {
            'entry.c': ({'kova_x_a'}, {'kova__x_missing'}),
            'other.c': ({'kova_x_other'}, {'kova_x_a'}),
        }
        self.assertEqual(list(closures('x', objects)), [])
        objects['entry.c'][1].clear()
        self.assertEqual(list(closures('x', objects)), ['# reach kova_x_a : entry.c'])
