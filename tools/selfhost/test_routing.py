"""Only narrow a package or receipt run for a known source graph."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import routing


class Selection(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory()))
        self.write('kova.toml', 'name = "compiler"')
        self.write('src/input/linux.kova')
        self.write('src/shared/macos.kova', 'import compiler::input')
        self.write('src/shared/linux.kova')
        self.write('src/other/read.kova')
        self.write('src/other/read.test.kova', 'import compiler::input')
        self.write('cmd/tool/main.kova', 'import compiler::shared')
        for driver in ('shared', 'other', 'generated'):
            base = 'tests/' + driver
            self.write(base + '/kova.toml', '[deps.compiler]\npath = "../.."')
            self.write(base + '/src/main.kova', 'import compiler::' + driver)
            self.write(base + '/receipt.toml', 'generate = "fixture.py"' if driver == 'generated' else 'argv = []')

    def write(self, name, text=''):
        path = self.root / 'compiler' / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)

    def test_only_edited_modules_but_transitive_drivers_across_hosts(self):
        changed = ['compiler/src/input/linux.kova']
        self.assertEqual(routing.test_modules(changed), ['src/input'])
        self.assertEqual(routing.receipt_selection(self.root, changed), (['generated', 'shared'], ['other']))

    def test_formatter_edits_keep_the_parser_module_in_development(self):
        focus = Path('src/parser/format.test.kova')
        files = {focus, Path('src/parser/parser.test.kova'), Path('src/checker/format.test.kova')}
        for path in ('compiler/src/parser/format.kova', f'compiler/{focus}'):
            modules = set(map(Path, routing.test_modules([path])))
            self.assertEqual(routing.test_targets(files, modules), [focus.parent])

    def test_missing_modules_widen_even_in_mixed_edits(self):
        package = self.root / 'compiler'
        with patch('routing.subprocess.run') as listing, patch('routing.subprocess.call', return_value=0) as run:
            listing.return_value.returncode = 0
            listing.return_value.stdout = 'src/shared/a.test.kova: example\n'
            for modules in ([], ['src/new'], ['src/input'], ['src/old', 'src/shared']):
                with self.subTest(modules=modules):
                    self.assertEqual(routing.run_tests('kova', package, modules, False), 0)
                    run.assert_called_once_with(['kova', 'test', package])
                    run.reset_mock()
            self.assertEqual(routing.run_tests('kova', package, ['src/shared'], True), 0)
            run.assert_called_once_with(['kova', 'test', '--no-cache', package / 'src/shared'])
            for text in ('', 'not a listing'):
                listing.return_value.stdout = text
                with self.assertRaises(ValueError):
                    routing.run_tests('kova', package, ['src/shared'], False)
            listing.return_value.returncode = 1
            self.assertEqual(routing.run_tests('kova', package, ['src/shared'], False), 1)
            self.assertEqual(run.call_count, 1)

    def test_many_file_selectors_run_once_and_propagate_failure(self):
        package = self.root / 'compiler'
        root = [f'src/{name}.test.kova: example\n' for name in 'abcd']
        leaves = ''.join(f'src/{name}/own.test.kova: example\n' for name in 'abcd')
        with patch('routing.subprocess.run') as listing, patch('routing.subprocess.call', return_value=1) as run:
            listing.return_value.returncode = 0
            listing.return_value.stdout = ''.join(root) + leaves
            self.assertEqual(routing.run_tests('kova', package, ['src'], True), 1)
            run.assert_called_once_with(['kova', 'test', '--no-cache',
                                         *(package / f'src/{name}.test.kova' for name in 'abcd')])
            run.reset_mock()
            run.return_value = 0
            listing.return_value.stdout = ''.join(root[:3]) + leaves
            modules = ['src', 'src/a']
            self.assertEqual(routing.run_tests('kova', package, modules, False), 0)
            targets = ('src/a', 'src/a.test.kova', 'src/b.test.kova', 'src/c.test.kova')
            run.assert_called_once_with(['kova', 'test', *(package / path for path in targets)])
            run.reset_mock()
            modules = [f'src/{name}' for name in 'abcd']
            self.assertEqual(routing.run_tests('kova', package, modules, False), 0)
            run.assert_called_once_with(['kova', 'test', *(package / m for m in modules)])

    def test_deletion_rename_mixed_or_unknown_inputs_widen_receipt_selection(self):
        for extra in ('compiler/src/old/name.kova', 'compiler/src/generated.inc', 'tools/helper.py'):
            with self.subTest(extra=extra):
                changed = ['compiler/src/input/linux.kova', extra]
                self.assertIsNone(routing.receipt_selection(self.root, changed))

    def test_audited_api_does_not_hide_a_new_transitive_user(self):
        self.write('src/parser/read.kova')
        self.write('src/checker/read.kova', 'import compiler::parser')
        self.write('tests/shared/src/main.kova', 'import compiler::checker')
        self.write('tests/shared/receipt.toml', 'argv = []\nvia = []')
        changed = ['compiler/src/parser/read.kova']
        self.assertIsNone(routing.receipt_selection(self.root, changed))
        self.write('src/input/macos.kova', 'import compiler::parser')
        self.write('src/checker/read.kova', 'import compiler::parser\nimport compiler::input')
        self.assertEqual(routing.receipt_selection(self.root, changed)[0], ['generated', 'shared'])

    def test_unclassified_declarations_and_empty_selection_widen(self):
        self.write('tests/shared/src/main.kova', 'import compiler::checker')
        self.write('tests/shared/receipt.toml', 'argv = []\nvia = []')
        self.write('src/checker/engine_new.kova', 'pub fn (e: Engine).read() {}\npub const VALUE = 0')
        self.assertIn('shared', routing.receipt_selection(self.root, ['compiler/src/checker/engine_new.kova'])[0])
        self.write('tests/generated/receipt.toml', 'argv = []\ngenerator_reads = []\ngenerate = ["fixture.py"]')
        self.write('src/unread/new.kova')
        self.assertIsNone(routing.receipt_selection(self.root, ['compiler/src/unread/new.kova']))

    def test_unclaimed_module_widens_even_with_another_hit_and_an_opaque_generator(self):
        self.write('src/new_module/read.kova')
        changed = ['compiler/src/input/linux.kova', 'compiler/src/new_module/read.kova']
        self.assertIsNone(routing.receipt_selection(self.root, changed))


class CheckPlan(unittest.TestCase):
    def test_every_ratchet_key_has_a_fixture_action(self):
        from check_contract import plan
        import oracle

        cases = {}
        for key in routing.command_ratchet(oracle.ROOT):
            cases.setdefault(key[0], set()).add(key)
        for name, required in cases.items():
            steps = plan(oracle.CASES / name, required)
            self.assertEqual({s.key for s in steps if s.obligation == 'equal'},
                             {('absent', *key) for key in required})

    def test_schedule_uses_original_lines_and_distinct_formatter_copy(self):
        from check_contract import plan

        case = Path(self.enterContext(TemporaryDirectory())) / 'subject/fmt_edit'
        case.mkdir(parents=True)
        (case / 'main.kova').touch()
        line = "CC='cc -g' check --apply=unused-import src/item"
        (case / 'tests.txt').write_text(f'# ignored\ndev\n{line}\ncheck\ncheck\n')
        required = {('subject/fmt_edit', 'check', 'check', 2)}
        steps = plan(case, required)
        self.assertEqual([(s.key[3:], s.argv[2:], s.obligation) for s in steps], [
            ((line, 1), ['--release', '--apply=unused-import', 'src/item'], 'state'),
            (('check', 1), ['--release', 'main.kova'], 'state'),
            (('check', 2), ['--release', 'main.kova'], 'equal'),
            (('default check', 1), ['--release', 'main.kova'], 'health'),
            (('format check', 1), ['main.kova'], 'health'),
            (('format check', 2), ['main.kova'], 'health'),
        ])
        (case / 'internals.txt').touch()
        self.assertEqual([s.key[3] for s in plan(case, set())], [line, 'check', 'check', 'format check', 'format check'])
        with self.assertRaisesRegex(ValueError, 'unscheduled'):
            plan(case, {('subject/fmt_edit', 'check', 'check', 3)})
