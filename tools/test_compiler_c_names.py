"""The compiler's C name check follows what its Kova code can see."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import compiler_c_names as names


class CompilerNames(unittest.TestCase):
    def test_nested_header_and_exports(self):
        with TemporaryDirectory() as tmp, patch.object(names, 'ROOT', Path(tmp)):
            src = names.ROOT / 'src'
            src.mkdir()
            (names.ROOT / 'c.h').write_text('#include "src/new.h"\n')
            (src / 'new.h').write_text('# include "more.inc"\n')
            header = src / 'more.inc'
            for line in ('typedef int kova_bad;', '#define kova_bad 1',
                         'static inline int kova_bad(void) { return 0; }'):
                header.write_text(line)
                with self.subTest(line=line), self.assertRaisesRegex(SystemExit, 'more.inc:1: `kova_bad`'):
                    names.main()
            header.write_text('// kova_bad\ntypedef int kovac_good;')
            names.main()
            for prefix in ('', 'pub '):
                (src / 'new.kova').write_text(prefix + 'export c fn kova_bad() {}\n')
                with self.subTest(prefix=prefix), self.assertRaisesRegex(SystemExit, 'new.kova:1: `kova_bad`'):
                    names.main()
