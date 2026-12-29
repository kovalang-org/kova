"""Only narrow a package run for a known layout."""
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import routing


class Selection(unittest.TestCase):
    def test_module_selection_includes_deleted_sources_and_commands_not_other_packages(self):
        paths = ['src/nested/checker/check.linux.kova', 'src/nested/checker/a.test.kova',
                 'src/deleted.kova', 'cmd/tool/main.kova', 'tests/cases/a/main.kova',
                 'README.md', 'src/host/host.c', 'src/hosted/os/linux/code.h', 'src/lower/testdata/example.kova']
        self.assertEqual(routing.test_modules(paths), ['cmd/tool', 'src', 'src/host', 'src/hosted', 'src/lower', 'src/nested/checker'])
        self.assertIsNone(routing.test_modules([*paths, 'kova.toml']))

    def test_test_targets_do_not_include_unaffected_descendants(self):
        files = set(map(Path, ['src/root.test.kova', 'src/a/own.test.kova', 'src/a/sub/child.test.kova',
                               'src/a/unaffected/other.test.kova', 'src/b/other.test.kova']))
        modules = set(map(Path, ['src', 'src/a', 'src/a/sub']))
        self.assertEqual(routing.test_targets(files, modules),
                         list(map(Path, ['src/a/own.test.kova', 'src/a/sub', 'src/root.test.kova'])))

    def test_std_adds_only_the_needs_audit_to_edited_modules(self):
        files = set(map(Path, ['src/std_needs.test.kova', 'src/other.test.kova', 'src/core/graph.test.kova']))
        modules = routing.test_modules(['lib/std/os/os.kova', 'src/core/recipes.kova'])
        self.assertEqual(routing.test_targets(files, set(map(Path, modules))),
                         [Path('src/core'), Path('src/std_needs.test.kova')])

    def test_formatter_edits_keep_the_parser_module_in_development(self):
        focus = Path('src/parser/format.test.kova')
        files = {focus, Path('src/parser/parser.test.kova'), Path('src/checker/format.test.kova')}
        for path in ('src/parser/format.kova', str(focus)):
            modules = set(map(Path, routing.test_modules([path])))
            self.assertEqual(routing.test_targets(files, modules), [focus.parent])

    def package(self, *files):
        package = Path(self.enterContext(TemporaryDirectory()))
        for file in files:
            (package / file).parent.mkdir(parents=True, exist_ok=True)
            (package / file).write_text('test "example" {}\n')
        return package

    def test_missing_modules_widen_even_in_mixed_edits(self):
        package = self.package('src/shared/a.test.kova')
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
            for text in ('', 'not a listing', 'src/shared/a.test.kova: other\n'):
                listing.return_value.stdout = text
                with self.assertRaises(ValueError):
                    routing.run_tests('kova', package, ['src/shared'], False)
            listing.return_value.returncode = 1
            self.assertEqual(routing.run_tests('kova', package, ['src/shared'], False), 1)
            self.assertEqual(run.call_count, 1)

    def test_many_file_selectors_run_once_and_propagate_failure(self):
        package = self.package(*(f'src/{name}.test.kova' for name in 'abcd'),
                               *(f'src/{name}/own.test.kova' for name in 'abcd'))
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
            (package / 'src/d.test.kova').unlink()
            listing.return_value.stdout = ''.join(root[:3]) + leaves
            modules = ['src', 'src/a']
            self.assertEqual(routing.run_tests('kova', package, modules, False), 0)
            targets = ('src/a', 'src/a.test.kova', 'src/b.test.kova', 'src/c.test.kova')
            run.assert_called_once_with(['kova', 'test', *(package / path for path in targets)])
            run.reset_mock()
            modules = [f'src/{name}' for name in 'abcd']
            self.assertEqual(routing.run_tests('kova', package, modules, False), 0)
            run.assert_called_once_with(['kova', 'test', *(package / m for m in modules)])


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
