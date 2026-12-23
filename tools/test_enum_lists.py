"""Kova has no way to list an enum's variants, so a constant array next to an enum does. A new variant that isn't in it
compiles, and whoever goes by the list passes over it."""
from pathlib import Path
import re
import unittest

SRC = Path(__file__).resolve().parents[1] / 'src'
LIST = re.compile(r'^(?:pub )?const (\w+): \[\w+\](\w+) = \[([^\]]*)\]', re.M)
# These come first in the enum, and what the others are asked for isn't among them: a check asks no other question.
FIRST_ONLY = {'QUESTIONS'}


def variants(text, enum):
    found = re.search(rf'^(?:pub )?enum {enum}\b[^{{]*{{\n(.*?)^}}', text, re.M | re.S)
    return re.findall(r'^    (\w+)', found[1], re.M) if found else None


def faults(text):
    """The lists that lack a variant or have them in another order, and how many lists there are."""
    wrong, count = [], 0
    for name, enum, body in LIST.findall(re.sub(r'//.*', '', text)):
        declared = variants(text, enum)
        if declared is None:
            continue
        count += 1
        listed = re.findall(rf'\b{enum}\.(\w+)', body)
        if name in FIRST_ONLY:
            declared = declared[:len(listed)]
        if listed != declared:
            wrong.append(f'{name}: {sorted(set(declared) ^ set(listed)) or "in another order"}')
    return wrong, count


class EnumLists(unittest.TestCase):
    def test_each_list_has_every_variant_at_its_place(self):
        count = 0
        for path in sorted(SRC.rglob('*.kova')):
            wrong, here = faults(path.read_text())
            count += here
            self.assertEqual(wrong, [], path.relative_to(SRC))
        self.assertGreater(count, 25)

    def test_a_list_that_lacks_one_is_found(self):
        text = 'enum Fact {\n    // One.\n    A,\n    B {\n        of: u32,\n    },\n    C,\n}\n\nconst FACTS: [_]Fact = [\n    Fact.A,\n    Fact.C, // the last\n]\n'
        self.assertEqual(faults(text), (["FACTS: ['B']"], 1))
        self.assertEqual(faults(text.replace('    Fact.A,\n', '    Fact.C,\n    Fact.B,\n').replace('Fact.C, //', 'Fact.A, //')), (['FACTS: in another order'], 1))
        self.assertEqual(faults(text.replace('Fact.A,', 'Fact.A, Fact.B,')), ([], 1))


if __name__ == '__main__':
    unittest.main()
