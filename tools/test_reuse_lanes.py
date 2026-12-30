"""The comparer of incremental/reuse.py finds each kind of difference, planted in a compiler that isn't one."""
import contextlib
import io
import random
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
harmed = filled and Path(store, 'file').read_text() != 'whole'
if store and not filled:
    Path(store, 'file').write_text('whole')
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
print('fail  "a test"' if plant == 'output' or harmed and plant == 'harmed' else 'pass  "a test"')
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
if every.startswith('says ') and os.environ.get('KOVA_INTERNAL_INDEX_DIR') and os.environ.get('KOVA_INTERNAL_REUSE') != 'off':
    print(every[5:], file=sys.stderr)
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
    def failures(self, plant, command, *, least=1 / 3, says=(), ways=('record',), **more):
        """What one edited program under one command prints with `plant` in the compiler."""
        with tempfile.TemporaryDirectory() as folder:
            kova = Path(folder) / 'kova'
            kova.write_text(COMPILER.format(python=sys.executable))
            kova.chmod(0o755)
            kova.with_name('plant').write_text(plant)
            files = {'main.kova': 'one'}
            program = reuse.Program('p', files, [reuse.Edit('an edit', files | {'main.kova': 'two'}, says=says)], least=least, **more)
            lanes = reuse.Lanes(kova, [command], folder, 1, ways=ways, repeat=lambda name, command: f'repeat {name} {command}')
            with contextlib.redirect_stdout(io.StringIO()) as printed:
                lanes.mode('mode', [program], 0)
            self.assertEqual(lanes.failed != 0, any(line.startswith(('STALE ', 'FAIL ')) for line in printed.getvalue().splitlines()))
            return printed.getvalue() if lanes.failed else ''

    def test_receipts_alone_cannot_pass_on_a_host_without_them(self):
        with patch.object(sys, 'platform', 'darwin'), contextlib.redirect_stdout(io.StringIO()) as printed:
            self.assertNotEqual(reuse.main(['kova', 'receipts', '--seed=1']), 0)
        self.assertNotIn('reuse: passed', printed.getvalue())

    def test_receipts_need_a_changed_executable_even_when_both_builds_agree(self):
        def build(argv, *, cwd, env):
            source = next(cwd.rglob('value.kova'))
            source.write_text(source.read_text().replace('return   ', 'return '))
            product = cwd / 'kova-out/dev' / ('app' if argv[-1] == '.' else 'show')
            product.parent.mkdir(parents=True, exist_ok=True)
            product.write_bytes(b'unchanged')
            return 0, '', ('reuse: receipt: sources changed\n'
                           'reuse: slice: 1 of 2 files, 1 of 2 declarations; 5% of the text\n'
                           'reuse: linked 5 of 7 definitions\n')

        with tempfile.TemporaryDirectory() as folder, patch.object(reuse, 'bounded', build):
            lanes = reuse.Lanes('kova', ['build'], folder, 1)
            with contextlib.redirect_stdout(io.StringIO()) as printed:
                reuse.receipts(lanes)
            self.assertEqual(lanes.failed, 2)
            self.assertEqual(printed.getvalue().count('the edit did not change the executable'), 2)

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
                ('output', 'run', '+fail  "a test"'),
                ('fill products', 'build', 'while filling'), ('fill products', 'run', 'while filling')):
            with self.subTest(plant):
                printed = self.failures(plant, command)
                self.assertIn(said, printed)
                self.assertIn('STALE ', printed)
                self.assertIn(f'again: repeat {"p" if plant.startswith("fill") else "an edit"} {command}', printed)

    def test_reuse_that_does_not_help_is_found(self):
        for plant, command, said in (
                ('restarts', 'check', 'started over'), ('kept', 'check', 'bodies kept: 0%'),
                ('kept', 'build', 'bodies kept: 0%'), ('linked', 'build', 'definitions linked: 0%'),
                ('silent', 'check', 'bodies kept: 0%'), ('silent', 'test', 'definitions linked: 0%')):
            with self.subTest(plant, command=command):
                self.assertIn(said, self.failures(plant, command))
                if plant != 'restarts':  # one edit may reuse nothing, but not all of them
                    self.assertIn('FAIL mode: ', self.failures(plant, command, least=None))

    def test_a_mode_in_which_nothing_builds_fails(self):
        self.assertIn('no program builds', self.failures('always exit', 'check'))

    def test_runs_that_agree_but_prove_nothing_fail(self):
        for plant, command, said in (
                ('always crash', 'check', 'the clean run crashed or never ended: exit -'),
                ('always reuse', 'check', 'the clean run reused: ')):
            with self.subTest(plant, command=command):
                printed = self.failures(plant, command)
                self.assertIn(said, printed)
                self.assertIn('FAIL an edit: ', printed)
        for command, said in (('build', 'products'), ('test', 'functions')):
            self.assertIn(f'FAIL mode: {command}: no program builds with {said} to compare', self.failures('always empty', command))
        with patch.object(reuse, 'TIMEOUT', 0.1):
            self.assertIn('never ended: exit none after 0.1 s', self.failures('always hang', 'check'))

    def test_a_clean_run_must_say_what_the_edit_is_for(self):
        self.assertEqual(self.failures('', 'check', says=('unused',)), '')
        self.assertIn('must say gone, and says unused', self.failures('', 'check', says=('gone',)))
        self.assertIn('says something before any edit', self.failures('', 'check', quiet=True))

    def test_compiler_commits_must_link_kept_code_in_most_sliced_images(self):
        whole = 'reuse: full: other: a C mark'
        sliced = 'reuse: slice: 1 of 9 files, 2 of 30 declarations; 7% of the text'
        files = {'kova.toml': ''}
        parts = {'exit': 0, 'functions': {'f': 1}, 'products': {'bin': 1}}

        def failures(mode, edits):
            lanes = reuse.Lanes(None, [command], None, 1, ways=('index',))
            program = reuse.Program('compiler', files, [reuse.Edit(str(i), files) for i in range(len(edits))], targets={command: '.'})
            clean = reuse.Result(parts, '')
            with patch.object(reuse, 'Runner') as runner, contextlib.redirect_stdout(io.StringIO()):
                runner.return_value.stored.return_value = []
                runs = [clean, clean]  # fill
                for how, linked in edits:
                    runs += [clean, reuse.Result(parts, f'{how}\nreuse: linked {linked} of 10 definitions, beside C\n')]
                runner.return_value.run.side_effect = runs
                lanes.mode(mode, [program], 0.5)
            return lanes.failed

        sample = [(sliced, 8), (whole, 0), (whole, 0)]
        for command in ('test', 'build'):
            self.assertFalse(failures('commits', sample))
            self.assertTrue(failures('commits', sample + [(sliced, 0)]))
            self.assertTrue(failures('commits', [(whole, 0)]))
            self.assertTrue(failures('commits', [(sliced, 0)]))
            self.assertTrue(failures('written', sample))

    def test_a_linkers_error_is_the_same_wherever_the_objects_are(self):
        said = '/usr/bin/ld: /tmp/kova-objects-{}/p-all.o: in function `f\':\n/usr/bin/ld: /tmp/kova-objects-{}/.work-{}/x.o: no\n'
        one, other = (reuse.WORK.sub('/kova-objects', said.format(*names)) for names in (('1a', '1a', '2b'), ('3c', '3c', '4d')))
        self.assertEqual(one, other)

    def test_a_damaged_store_that_is_used_is_found(self):
        self.assertEqual(self.failures('', 'check', harm=2), '')
        self.assertIn('by the record, its file cut off at byte 0 of 5', self.failures('harmed', 'check', harm=2))

    def test_a_check_by_the_index_must_say_how_it_went(self):
        def faults(report, exit=0, one_body=True, clean='reuse: 30 bodies checked, 0 skipped\n', files=('kova.toml',)):
            runs = [reuse.Result({'exit': exit}, clean), reuse.Result({'exit': exit}, report)]
            return ' '.join(reuse.judge('check', *runs, None, 'index', reuse.Edit('', dict.fromkeys(files, ''), one_body=one_body))[0])
        part, whole = 'reuse: slice: 1 of 9 files, 2 of 30 declarations; 7% of the text\n', 'reuse: full: a manifest changed\n'
        self.assertEqual((faults(part), faults(whole, one_body=False), faults(whole, 1, False)), ('', '', ''))
        self.assertIn('everything was checked: a manifest changed', faults(whole))
        # A slice may say an error too.
        self.assertEqual(faults(part, 1), '')
        for report in ('', part + whole, 'reuse: index: written\n'):
            self.assertIn('it must say once', faults(report))
        self.assertEqual(faults('reuse: index: written\n', one_body=False), '')
        # One verdict per check, even if the first pass wrote an index before adding marks.
        clean = 'reuse: 30 bodies checked, 0 skipped\n'
        twice = clean + reuse.RECHECK + clean
        marked = part + 'reuse: index: written\n' + reuse.RECHECK
        self.assertEqual(faults(marked + part, clean=twice, one_body=False), '')
        self.assertIn('it must say once', faults(marked, clean=twice, one_body=False))
        self.assertIn('it must say once', faults(part + part + reuse.RECHECK, clean=twice))
        self.assertIn('expected 2 checks', faults(part, clean=twice))
        # It ended before its bodies.
        self.assertEqual(faults('', 1, clean=''), '')
        # A file without a package keeps nothing.
        self.assertEqual(faults('', files=('one.kova',)), '')

    def test_a_body_that_says_nothing_alone_is_found(self):
        files = {'src/a.kova': 'fn one() {\n    x\n}\n\nfn two() {\n    y\n}\n'}

        def missed(line, how, code='unknown-name'):
            return reuse.missed_alone(files, f'src/a.kova:{line}:5: error[{code}]: no\nreuse: alone: src/a.kova one: {how}\n').wrong
        self.assertEqual(missed(2, 'silent'), ['src/a.kova:2: unknown-name in `one`, which alone says nothing'])
        for said in (missed(2, 'said unknown-name: x'), missed(2, 'said refused: why'), missed(6, 'silent'), missed(2, 'silent', 'unused-function')):
            self.assertEqual(said, [])
        self.assertEqual(reuse.missed_alone(files, 'reuse: alone: src/a.kova one: said private: x\n').needless, ['private in `one` of src/a.kova'])

    def test_a_body_that_the_slice_did_not_ask_for_is_found_beside_one_that_it_did(self):
        before = {'src/a.kova': 'fn one() {\n    x\n}\n\nfn two() {\n    y\n}\n', 'src/b.kova': 'fn three() {\n    x\n}\n'}
        said = ''.join(f'src/{path}.kova:{line}:5: error[no-name]: no\n' for path, line in (('a', 2), ('a', 6), ('b', 2)))
        runs = [reuse.Result({'exit': 1, 'output': said, 'diagnostics': ''}, ''),
                reuse.Result({'exit': 1, 'output': said, 'diagnostics': ''}, 'reuse: full: said no-name\nreuse: again: src/a.kova one: member x\n')]
        found = reuse.judge('check', *runs, None, 'index', reuse.Edit('', before | {'src/b.kova': 'fn three() {\n    z\n}\n'}), {path: text.encode() for path, text in before.items()})[0]
        self.assertEqual(found, ['src/a.kova:6: no-name in `two`, which the slice didn\'t ask for'])

    def test_an_aimed_edit_knows_what_it_changed(self):
        files = {'src/a.kova': 'pub fn one(n: u32) u32 {\n    return n\n}\n\nfn two() u32 {\n    return one(1)\n}\n'}
        made = list(reuse.planted.edits(files, reuse.random.Random(1), 4, kinds=reuse.planted.HEADS))
        self.assertTrue(made)
        for what, changed in made:
            self.assertEqual(reuse.names_changed(files, changed), {what.rpartition(': ')[2]})

    def test_a_name_that_chooses_nothing_fails(self):
        with contextlib.redirect_stdout(io.StringIO()) as printed:
            code = reuse.main(['kova', 'cases', '--only=none', '--commands=check'])
        self.assertEqual((code, printed.getvalue().count('nothing was compared')), (1, 1))

    def test_run_alone_with_no_runnable_program_fails(self):
        self.assertIn('nothing was compared', self.failures('', 'run', waits=True))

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

    def test_a_case_taken_apart_has_a_file_for_each_declaration(self):
        case = {'main.kova': 'import std\n\nstruct A {\n    n: u32,\n}\n\nfn b(a: A) std::Duration {\n    return 1s\n}\n\nfn main() {\n}\n'}
        apart = reuse.case_edits.apart(case)
        self.assertEqual(sum('struct A' in text for text in apart.values()), 1)
        [b] = [text for text in apart.values() if 'fn b' in text]
        self.assertTrue(b.startswith('import std\n') and 'struct A' not in b)
        self.assertIn('fn main', apart['src/main.kova'])
        self.assertIsNone(reuse.case_edits.apart({'main.kova': 'fn main() {\n}\n'}))
        made = [list(reuse.case_edits.chains(apart, random.Random('7'), 6)) for _ in range(2)]
        self.assertEqual(made[0], made[1])
        self.assertTrue(all(changed != apart for what, changed in made[0][:1]))

    def test_case_edits_leave_links_alone_even_when_the_target_goes(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        case = root / 'sample'
        links = {'src/alias.kova': reuse.Link('part.kova'), 'vendor/kova.toml': reuse.Link('missing'),
                 'alias': reuse.Link('src'), 'testdata/data': reuse.Link('../input.txt')}
        fixture = links | {'input.txt': b'words'}
        reuse.put(case, fixture | {'kova.toml': '', 'src/part.kova': 'fn first() {}\n\nfn second() {}\n'})
        self.assertEqual(set(reuse.bodies(reuse.tree(case))), {'src/part.kova'})
        with patch('chunks.case_paths', return_value={'sample': case}):
            programs = list(reuse.varied(None, 7, 1, None, root))
            arriving = list(reuse.cases(None, None, root, blank=True))
        self.assertEqual(len(arriving), 1)
        self.assertEqual([p.name for p in programs], ['sample', 'sample/apart'])
        for program in programs + arriving:
            self.assertTrue(program.edits)
            for step in [program, *program.edits]:
                self.assertLessEqual(fixture.items(), step.files.items())
        reuse.put(case, links)
        self.assertEqual(reuse.tree(case), links)

    def test_programs_follow_from_their_seed(self):
        def edits(only=None):
            return {edit.name: edit.files for p in reuse.programs(None, 5, 3, only) for edit in p.edits}

        settle, reuse.formatted = reuse.formatted, lambda _, files: files
        self.addCleanup(setattr, reuse, 'formatted', settle)
        every = edits()
        self.assertEqual(every, edits())
        self.assertEqual({'2.3': every['2.3']}, edits('2.3'))

    def test_one_more_case_leaves_the_others_picked(self):
        named = [(f'case{i}', i) for i in range(500)]
        picked = reuse.some(named, 1, 8)
        self.assertEqual(len(picked), 8)
        self.assertNotEqual(picked, reuse.some(named, 2, 8))
        for i in range(50):
            self.assertLessEqual(len(set(picked) - set(reuse.some([*named, (f'new{i}', i)], 1, 8))), 1)


if __name__ == '__main__':
    unittest.main()
