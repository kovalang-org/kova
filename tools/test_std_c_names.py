import unittest

from std_c_names import closures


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
