"""What tools/profile makes of samples; the recording itself needs a processor that has them."""
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent / 'profile'))
import judge  # noqa: E402
import layout  # noqa: E402
import record  # noqa: E402
import samples  # noqa: E402

MAP = 'a::main\t00000000000000aa\t100\t100\n0\t8\t40\n1\t40\t60\n3\t60\t100\na::leaf<u8, b::T>\t00000000000000bb\t50\t50\n0\t0\t20\n2\t20\t50\n'
NM = ('0000000000001000 0000000000000064 T a::main\n0000000000001080 0000000000000032 t a::leaf<u8, b::T>\n'
      '0000000000001100 0000000000000010 t std::packed\n0000000000002000 0000000000000010 T memcpy\n')


def code():
    with tempfile.TemporaryDirectory() as tmp:
        path = Path(tmp) / 'blocks'
        path.write_text(MAP)
        with patch('subprocess.check_output', return_value=NM):
            return layout.Code('kova', layout.read_map(path))


class Profile(unittest.TestCase):
    def test_lines_of_code_become_blocks(self):
        made = code()
        # From the prologue through block 1; a whole callee; and a pair that leaves its function.
        lines = {(0x1000, 0x1000 + 50): 2.0, (0x1080, 0x1080 + 10): 9.0, (0x1000, 0x1090): 100.0, (0x1100, 0x1104): 1.0}
        ran, calls = made.weigh(lines, {(0x1000 + 50, 0x1080): 2.0, (0x1090, 0x1000 + 60): 2.0, (0x1000 + 55, 0x1100): 1.0})
        self.assertEqual(ran, {'a::main': {0: 2.0, 1: 2.0}, 'a::leaf<u8, b::T>': {0: 9.0}, 'std::packed': {0: 1.0}})
        self.assertEqual(calls, {('a::main', 'a::leaf<u8, b::T>'): 2.0, ('a::main', 'std::packed'): 1.0})
        text = layout.profile(made, ran, calls, [{'a::main': {3}}, ran])
        self.assertEqual(text, 'kova layout profile 1\na::main\t00000000000000aa\t0-1,3\n'
                               'a::leaf<u8, b::T>\t00000000000000bb\t0\nstd::packed\t0000000000000000\t0\n')
        self.assertEqual(layout.read_profile(text)['a::main'], ('00000000000000aa', {0, 1, 3}))

    def test_ranges(self):
        self.assertEqual(layout.ranges({0, 1, 2, 4, 7, 8}), '0-2,4,7-8')

    def test_each_command_weighs_the_same(self):
        def found(count, line):
            made = samples.Samples()
            made.count = count
            made.lines[line] = count
            return made

        lines, _ = record.merge({('a', 'check', 'first'): found(10, (0, 1)), ('b', 'check', 'first'): found(1000, (0, 2)),
                                 ('a', 'check', 'edit'): found(5, (0, 3)), ('a', 'release', 'first'): found(7, (0, 4))})
        self.assertEqual({k: round(v) for k, v in lines.items()}, {(0, 1): 125000, (0, 2): 125000, (0, 3): 250000, (0, 4): 500000})

    def test_verdict(self):
        self.assertEqual([judge.verdict(*x) for x in ((3, 1), (3, 2), (0.4, 0.1), (-5, 0.5))], ['SLOWER', 'same', 'same', 'faster'])


if __name__ == '__main__':
    unittest.main()
