"""The comparer of incremental/reuse.py finds each kind of difference, planted in a compiler that isn't one."""
import contextlib
import io
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).with_name('incremental')))
import reuse  # noqa: E402
import reuse_programs  # noqa: E402

# Its only reuse is of the planted fault: with a store that an earlier run filled, it does what `plant` says.
COMPILER = '''#!{python}
import os
from pathlib import Path
import sys
import time
command, plant = sys.argv[1], Path(__file__).with_name('plant').read_text()
main, store = Path('main.kova'), os.environ.get('KOVA_INTERNAL_REUSE_DIR')
if os.environ.get('KOVA_INTERNAL_REUSE') == 'off':
    store = None
filled = store and Path(store, 'file').exists()
if store:
    Path(store, 'file').touch()
if not filled:
    plant = plant if store and plant.startswith('fill ') else ''
every = Path(__file__).with_name('plant').read_text()
if every == 'always crash':
    os.abort()
if every == 'always hang':
    time.sleep(60)
code = main.read_bytes()
rows = [['one', '1'], ['two', '2']]
kept, linked = (9, 9) if filled else (0, 0)
if plant == 'functions':
    rows[1][1] = '3'
elif plant == 'order':
    rows.reverse()
elif plant.endswith('products'):
    code += b'stale'
elif plant == 'sources':
    main.write_text('formatted')
elif plant in ('kept', 'linked'):
    kept, linked = (0, 9) if plant == 'kept' else (9, 0)
print('fail  "a test"' if plant == 'output' else 'pass  "a test"')
if plant != 'diagnostics':
    print('warning[unused]', file=sys.stderr)
if plant == 'restarts':
    print('reuse: starting again: why', file=sys.stderr)
if every == 'always reuse':
    kept, linked = 9, 9
if (store or every == 'always reuse') and plant != 'silent':
    print(f'reuse: 1 files, 1 unchanged; {{10 - kept}} bodies checked, {{kept}} skipped', file=sys.stderr)
    if command != 'check':
        print(f'reuse: linked {{linked}} of 10 definitions', file=sys.stderr)
if command == 'build' and every != 'always empty':
    Path('kova-out').mkdir()
    Path('kova-out/program').write_bytes(code)
if command == 'test' and every != 'always empty':
    dump = [f'frag-order\\t1\\thosted\\t{{i}}\\t{{hashed}}' for i, (_, hashed) in enumerate(rows)]
    dump += [f'frag\\thosted\\t{{name}}\\traw\\t{{hashed}}' for name, hashed in rows]
    Path(os.environ['KOVA_INTERNAL_RESULT_HASHES']).write_text('\\n'.join(sorted(dump)))
sys.exit(plant == 'exit' or every == 'always exit')
'''


class ReuseLanesTest(unittest.TestCase):
    def failures(self, plant, command, *, least=1 / 3):
        """What one edited program under one command prints with `plant` in the compiler."""
        with tempfile.TemporaryDirectory() as folder:
            kova = Path(folder) / 'kova'
            kova.write_text(COMPILER.format(python=sys.executable))
            kova.chmod(0o755)
            kova.with_name('plant').write_text(plant)
            files = {'main.kova': 'one'}
            program = reuse.Program('p', files, [reuse.Edit('an edit', files | {'main.kova': 'two'})], least=least)
            lanes = reuse.Lanes(kova, [command], folder, 1, repeat=lambda name, command: f'repeat {name} {command}')
            with contextlib.redirect_stdout(io.StringIO()) as printed:
                lanes.mode('mode', [program], 0)
            self.assertEqual(lanes.failed != 0, 'STALE' in printed.getvalue())
            return printed.getvalue() if lanes.failed else ''

    def test_a_right_compiler_passes(self):
        for command in reuse.COMMANDS:
            self.assertEqual(self.failures('', command), '')

    def test_each_planted_difference_is_found_and_named(self):
        for plant, command, said in (
                ('exit', 'check', 'exit: clean 0, reusing 1'),
                ('output', 'test', '+fail  "a test"'),
                ('diagnostics', 'check', '-warning[unused]'),
                ('sources', 'check', 'sources: 1 differ: main.kova'),
                ('products', 'build', 'products: 1 differ: kova-out/program'),
                ('functions', 'test', 'functions: 1 differ: hosted two'),
                ('order', 'test', 'order: 2 differ'),
                ('fill products', 'build', 'while filling')):
            with self.subTest(plant):
                printed = self.failures(plant, command)
                self.assertIn(said, printed)
                self.assertIn(f'again: repeat {"p" if plant.startswith("fill") else "an edit"} {command}', printed)

    def test_reuse_that_does_not_help_is_found(self):
        for plant, command, said in (
                ('restarts', 'check', 'started over'), ('kept', 'check', 'bodies kept: 0%'),
                ('kept', 'build', 'bodies kept: 0%'), ('linked', 'build', 'definitions linked: 0%'),
                ('silent', 'check', 'bodies kept: 0%'), ('silent', 'test', 'definitions linked: 0%')):
            with self.subTest(plant, command=command):
                self.assertIn(said, self.failures(plant, command))
                if plant != 'restarts':  # one edit may reuse nothing, but not all of them
                    self.assertIn('STALE mode: ', self.failures(plant, command, least=None))

    def test_a_mode_in_which_nothing_builds_fails(self):
        self.assertIn('no program builds', self.failures('always exit', 'check'))

    def test_runs_that_agree_but_prove_nothing_fail(self):
        for plant, command, said in (
                ('always crash', 'check', 'the clean run crashed or never ended: exit -'),
                ('always reuse', 'check', 'the clean run reused: ')):
            with self.subTest(plant, command=command):
                printed = self.failures(plant, command)
                self.assertIn(said, printed)
                self.assertIn('STALE an edit: ', printed)
        for command, said in (('build', 'products'), ('test', 'functions')):
            self.assertIn(f'STALE mode: {command}: no program builds with {said} to compare', self.failures('always empty', command))
        with patch.object(reuse, 'TIMEOUT', 0.1):
            self.assertIn('never ended: exit none after 0.1 s', self.failures('always hang', 'check'))

    def test_a_name_that_chooses_nothing_fails(self):
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            code = reuse.main(['kova', 'cases', '--only=none', '--commands=check'])
        self.assertEqual((code, printed.getvalue().count('nothing was compared')), (1, 1))

    def test_written_edits_change_the_program_once_each(self):
        d = reuse_programs.described()
        names = []
        for c, edits in ((False, reuse.text_edits()), (True, reuse.c_edits())):
            base = reuse_programs.sources(d, c=c)
            for name, changes in edits:
                names.append(name)
                self.assertEqual(reuse.edited(base, changes) == base, name.startswith('nothing'), name)
        for name, change in reuse.described_edits():
            names.append(name)
            self.assertNotEqual(reuse_programs.sources(change(d)), reuse_programs.sources(d), name)
        self.assertEqual(len(names), len(set(names)))

    def test_programs_follow_from_their_seed(self):
        def edits(only=None):
            return {edit.name: edit.files for p in reuse.programs(None, 5, 3, only) for edit in p.edits}

        settle, reuse.formatted = reuse.formatted, lambda _, files: files
        self.addCleanup(setattr, reuse, 'formatted', settle)
        every = edits()
        self.assertEqual(every, edits())
        self.assertEqual({'2.3': every['2.3']}, edits('2.3'))


if __name__ == '__main__':
    unittest.main()
