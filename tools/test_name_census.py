"""A name can lead to the right word at the wrong place in both checks."""
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from incremental.name_census import census


class MemberTargets(unittest.TestCase):
    def test_a_use_is_not_a_declaration(self):
        source = '''enum Choice {
    Some {
        count: u32,
    },
}

struct Empty {}

fn make() Choice {
    return Choice.Some{
        count: 1,
    }
}
'''
        with TemporaryDirectory() as folder, redirect_stdout(StringIO()):
            root = Path(folder) / 'src'
            root.mkdir()
            (root / 'a.kova').write_text(source)
            for kind, word in [('variant', 'Some'), ('field', 'count')]:
                at = source.rindex(word)
                row = f'src/a.kova:{at}-{at + len(word)} uses {kind} {word} src/a.kova:'
                checks = {kind.encode(): ()}
                census(root, [(row + str(source.index(word)) + ' : -').encode()], None, checks)
                with self.assertRaisesRegex(ValueError, f'not a {kind} declaration'):
                    census(root, [(row + str(at) + ' : -').encode()], None, checks)
