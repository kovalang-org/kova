import tempfile
import unittest
from pathlib import Path

import std_demand


class StdDemandTest(unittest.TestCase):
    def test_the_frozen_copy_matches(self):
        frozen = std_demand.ROOT / 'src/std_demand.txt'
        if not frozen.exists():
            self.skipTest('no frozen compiler')
        self.assertEqual(frozen.read_bytes(), (std_demand.ROOT / 'compiler/std_demand.txt').read_bytes())

    def test_write_updates_the_frozen_copy_only_where_it_exists(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / 'compiler').mkdir()
            std_demand.write('one\n', root)
            self.assertEqual((root / 'compiler/std_demand.txt').read_text(), 'one\n')
            self.assertFalse((root / 'src').exists())
            (root / 'src').mkdir()
            (root / 'src/std_demand.txt').write_text('old\n')
            std_demand.write('two\n', root)
            self.assertEqual((root / 'src/std_demand.txt').read_text(), 'two\n')


if __name__ == '__main__':
    unittest.main()
