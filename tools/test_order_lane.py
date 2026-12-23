"""The comparer of incremental/orders.py finds each kind of difference, planted in a compiler that isn't one."""
import contextlib
import io
from pathlib import Path
import sys
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).with_name('incremental')))
import orders  # noqa: E402
import reuse  # noqa: E402

# A program of two functions, one with a task. Made backwards, it does what `plant` says; `always` plants hold in both orders.
COMPILER = '''#!{python}
import os
from pathlib import Path
import sys
command, plant = sys.argv[1], Path(__file__).with_name('plant').read_text()
backwards = 'KOVA_INTERNAL_UNITS_BACKWARDS' in os.environ
if plant.startswith('checked '):
    plant = plant[8:] if 'KOVA_INTERNAL_CHECK_BACKWARDS' in os.environ else ''
elif not backwards and not plant.startswith('always'):
    plant = ''
made = {{'function one': ['kova one', 'core task 1.run.one'], 'function two': ['kova two'], 'startup': ['kova_main']}}
asked = {{'function one': ['1\\tFn\\\\\\\\0', '2\\tType'], 'function two': ['1\\tType'], 'startup': []}}
if plant == 'unnoted':
    asked['function one'].pop()
if plant in ('wrong unit', 'always wrong unit'):
    made['function two'].append(made['function one'].pop())
if plant == 'other units':
    made['adapter two'] = asked['adapter two'] = []
lines = ['image']
for unit in reversed(made) if backwards else made:
    lines += ['unit\\t' + ('unknown' if plant == 'unknown' else 'known') + '\\t' + unit]
    lines += ['made\\t' + name for name in made[unit]] + ['asked\\t' + name for name in asked[unit]]
if plant != 'always silent':
    Path(os.environ['KOVA_INTERNAL_UNIT_READS']).write_text('\\n'.join(lines * (1 + (plant == 'other images'))) + '\\n')
print('out' + plant * (plant == 'output'))
if command == 'build':
    Path('kova-out').mkdir()
    Path('kova-out/program').write_text(plant * (plant == 'products'))
sys.exit(plant in ('exit', 'always exit'))
'''


class OrderLaneTest(unittest.TestCase):
    def printed(self, plant, command='build'):
        """Whether one program fails with `plant` in the compiler, and what is said of it."""
        with tempfile.TemporaryDirectory() as folder:
            kova = Path(folder) / 'kova'
            kova.write_text(COMPILER.format(python=sys.executable))
            kova.chmod(0o755)
            kova.with_name('plant').write_text(plant)
            lane = orders.Orders(kova, [command], folder, 1, repeat=lambda name, command: f'repeat {name} {command}')
            with contextlib.redirect_stdout(io.StringIO()) as out:
                failed = lane.mode('mode', [reuse.Program('p', {'main.kova': 'one'}, [], must_build=True)])
            self.assertEqual(failed != 0, 'DIFFERS' in out.getvalue())
            return out.getvalue()

    def test_a_right_compiler_passes(self):
        for command in orders.COMMANDS:
            self.assertEqual(self.printed('', command),
                             f'mode: {command}: 1 programs, 1 images, 3 units (0 not known), 3 questions\n')

    def test_each_planted_difference_is_found_and_named(self):
        for plant, said in (
                ('exit', 'exit: forwards 0, backwards 1'),
                ('output', '+outoutput'),
                ('products', 'products: 1 differ: kova-out/program'),
                ('checked exit', 'exit: forwards 0, checked backwards 1'),
                ('checked output', '+outoutput'),
                ('checked products', 'products: 1 differ: kova-out/program'),
                ('unnoted', 'unit function one\n    asked only forwards: '),
                ('wrong unit', 'unit function two\n    made only backwards: core task 1.run.one'),
                ('always wrong unit', 'not its own: unit function two made core task 1.run.one'),
                ('unknown', 'reads that nobody knows only backwards'),
                ('other units', 'units made only backwards: adapter two'),
                ('other images', '1 images forwards, 2 backwards'),
                ('always exit', 'exit 1: '),
                ('always silent', 'nothing was compared')):
            with self.subTest(plant):
                printed = self.printed(plant)
                self.assertIn(said, printed)
                if plant != 'always silent':
                    self.assertIn('again: repeat p build', printed)

    def test_a_definition_belongs_to_the_unit_it_is_named_for(self):
        for unit, made in (('function f', 'core closure c0.f'), ('function f', 'core closure c1.c0.f'),
                           ('function f', 'core task 7.run.c0.f'), ('function f', 'core blocking bf'), ('table t', 'core witness t'),
                           ('method m.t', 'core witness method m.t'), ('adapter core closure d1.f', 'core closure d1.f'), ('startup', 'kova_main')):
            self.assertFalse(orders.foreign(unit, made), made)
        for unit, made in (('function f', 'kova g'), ('table t', 'core witness method m.t'), ('function f', 'core adapter f'),
                           ('adapter core closure c0.f', 'core closure c0.f')):
            self.assertTrue(orders.foreign(unit, made), made)

    def test_every_question_has_a_name(self):
        names = orders.questions()
        self.assertGreater(len(names), 40)
        self.assertEqual(len(names), len(set(names.values())))


if __name__ == '__main__':
    unittest.main()
