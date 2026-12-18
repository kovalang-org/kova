import unittest

from lowering_receipt import census


class Census(unittest.TestCase):
    def test_image_refusal_is_not_a_body_probe(self):
        counts, reasons = census(['image-refused\t42\tunsupported settings\n'], 42)
        self.assertEqual(counts, {'image-refused': 42})
        self.assertEqual(reasons, {'unsupported settings': 42})

    def test_reasons_only_count_blocked_rows(self):
        counts, reasons = census([
            'match\t0\tC\tmain', 'blocked\t1\tkova\tf\tno prototype',
            'differs\t2\tkova\tg', 'blocked\t3\tkova\th\tno prototype',
            'unattributed\t4\tkova\ti', 'summary',
        ], 5)
        self.assertEqual(counts, {'match': 1, 'blocked': 2, 'differs': 1, 'unattributed': 1})
        self.assertEqual(reasons, {'no prototype': 2})

    def test_incomplete_or_repeated_rows_fail(self):
        row = 'match\t0\tC\tmain'
        for rows in ([], [row], [row, row], ['image-refused\t3\tunsupported settings']):
            with self.subTest(rows=rows), self.assertRaises(ValueError):
                census(rows, 2)
