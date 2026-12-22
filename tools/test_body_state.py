"""A field that a body would hand to the next one is found, in the walk and in the records it keeps."""
import unittest

import body_state


class BodyState(unittest.TestCase):
    def setUp(self):
        self.texts = {file: (body_state.ROOT / body_state.WHERE / file).read_text()
                      for file, _, _ in body_state.RECORDS}

    def test_the_tree_is_clean(self):
        self.assertEqual(list(body_state.findings(self.texts)), [])

    def test_a_new_field_must_be_set_back_or_named(self):
        for file, record, _ in body_state.RECORDS:
            with self.subTest(record=record):
                head = f'struct {record} {{\n'
                self.assertIn(head, self.texts[file])
                changed = self.texts | {file: self.texts[file].replace(head, head + '    left_over: bool = false,\n')}
                self.assertEqual([line.split('`')[1] for line in body_state.findings(changed)], [f'{record}.left_over'])

    def test_the_two_fields_that_were_once_left_over(self):
        # A number of one file vouched for a view in the next; a method's name was read in another file's text.
        file = 'forward.kova'
        for name, line in (('scalars', '    s.scalars->clear()\n'), ('method', '    s.method = null\n')):
            with self.subTest(field=name):
                self.assertEqual(self.texts[file].count(line), 1)
                changed = self.texts | {file: self.texts[file].replace(line, '')}
                self.assertEqual([found.split('`')[1] for found in body_state.findings(changed)], [f'Forward.{name}'])

    def test_a_field_that_is_set_back_no_longer_stays(self):
        file = 'forward.kova'
        changed = self.texts | {file: self.texts[file].replace('    s.hidden_places->clear()\n',
                                                              '    s.hidden_places->clear()\n    s.walks = 0\n', 1)}
        self.assertEqual([line.split('`')[1] for line in body_state.findings(changed)], ['Forward.walks'])


if __name__ == '__main__':
    unittest.main()
