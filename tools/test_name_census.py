"""A name can lead to the right word at the wrong place in both checks."""
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
from tempfile import TemporaryDirectory
import re
import unittest

from incremental.name_census import census, heads


class MemberTargets(unittest.TestCase):
    def test_marks_leave_member_heads_at_the_name(self):
        source = b'''#key("kind")
enum Choice {
    Outline #value("outline"),
    // Ignored #value("ignored"),
    Some
    #value("some") {
        count: u32 #key("count"),
    },
    Last #value("last")
}
'''
        self.assertEqual(sorted((source[start:end], kind) for start, end, kind in heads(source)), [
            (b'Last', 'variant-head'), (b'Outline', 'variant-head'), (b'Some', 'variant-head'),
            (b'count', 'field-head'),
        ])

    def test_only_the_first_mark_matters_to_the_head(self):
        source = b'enum Choice {\n    First #value("one") #value("two"),\n    Last\n}\n'
        self.assertEqual([source[start:end] for start, end, _ in heads(source)], [b'First', b'Last'])

    def test_a_use_is_not_a_declaration(self):
        source = '''enum Choice {
    Some #value("some") {
        count:
    Some #key("n"),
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
            # The census requires a complete dump, even when only checking member destinations.
            complete = {m.start(): f'src/a.kova:{m.start()}-{m.end()} uses : -'.encode()
                        for m in re.finditer(r'\b(?:Choice|Some|count|Empty|make)\b', source)}
            for kind, word, at in [('variant', 'Some', source.index('Some #key')),
                                   ('variant', 'Some', source.rindex('Some')),
                                   ('field', 'count', source.rindex('count'))]:
                row = f'src/a.kova:{at}-{at + len(word)} uses {kind} {word} src/a.kova:'
                checks = {kind.encode()}
                rows = complete.copy()
                start = source.index(word)
                rows[at] = f'{row}{start} : -'.encode()
                with self.assertRaisesRegex(ValueError, f'missing {kind} declaration row'):
                    census(root, rows.values(), None, checks)
                rows[start] = (f'src/a.kova:{start}-{start + len(word)} declares {kind} {word} '
                               f'src/a.kova:{start} : -').encode()
                census(root, rows.values(), None, checks)
                # Even a self-consistent declaration row must be at a declaration in the source.
                rows[at] = f'{row}{at} : -'.replace(' uses ', ' declares ').encode()
                with self.assertRaisesRegex(ValueError, f'not a {kind} declaration'):
                    census(root, rows.values(), None, checks)

    def test_foreign_import_is_not_an_abi_marker(self):
        with TemporaryDirectory() as folder, redirect_stdout(StringIO()):
            root = Path(folder) / 'src'
            root.mkdir()
            for name, declaration in [('c', 'fn f() {}'), ('js', 'struct F {}')]:
                source = f'import {name}\n\n{declaration}\n'
                (root / 'a.kova').write_text(source)
                at = source.index(declaration) + declaration.index(' ') + 1
                with self.assertRaisesRegex(SystemExit, 'import'):
                    census(root, [f'src/a.kova:{at}-{at + 1} uses : -'.encode()], None, set())
