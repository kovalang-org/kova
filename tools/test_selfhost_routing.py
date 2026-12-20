import tempfile
import unittest
from pathlib import Path

from selfhost import routing


class ReceiptRouting(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.write('kova.toml', 'name = "compiler"\n[deps]\ncache = { path = "vendor/cache" }\n')
        self.write('src/root.kova', 'import compiler :: middle as alias\n')
        self.write('src/middle/a.kova', 'import compiler::nested::checker // implementation\n')
        self.write('src/middle/b.kova', '')
        self.write('src/nested/checker/check.linux.kova', '')
        self.write('src/lower/lower.kova', '')
        self.driver('direct', 'import compiler::nested::checker\n')
        self.driver('indirect', 'import compiler\n', 'host = "linux-x86_64"\n')
        self.driver('lower', 'import compiler::lower\n')

    def write(self, relative, content):
        file = self.root / 'compiler' / relative
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(content)
        return file

    def driver(self, name, source, spec=''):
        self.write(f'tests/{name}/kova.toml', f'name = "{name}"\n[deps]\ncompiler = {{ path = "../.." }}\n')
        self.write(f'tests/{name}/src/main.kova', source)
        self.write(f'tests/{name}/receipt.toml', 'argv = ["receipt"]\n' + spec)

    def select(self, *paths):
        return routing.receipt_selection(self.root, paths)

    def test_direct_and_transitive_imports_including_nested_and_root_modules(self):
        self.assertEqual(self.select('compiler/src/nested/checker/check.linux.kova'),
                         (['direct', 'indirect'], ['lower']))
        self.assertEqual(self.select('compiler/src/middle/b.kova'), (['indirect'], ['direct', 'lower']))
        self.assertEqual(self.select('compiler/src/lower/lower.kova'), (['lower'], ['direct', 'indirect']))

    def test_recorded_rows_do_not_run_the_checker_engine(self):
        self.write('src/checker/engine_moves.kova', 'pub fn (e: mut Engine)->run() {}')
        self.write('src/checker/row_hash.kova', '')
        self.driver('rows', 'import compiler::checker', 'via = []')
        self.driver('check', 'import compiler::checker', 'via = ["checker.Engine"]')
        self.assertEqual(self.select('compiler/src/checker/engine_moves.kova')[0], ['check'])
        self.assertEqual(self.select('compiler/src/checker/row_hash.kova')[0], ['check', 'rows'])

    def test_direct_and_indirect_parser_and_native_users(self):
        # Keep the import graph fixed: real compiler imports can change independently of routing.
        parser, native = 'compiler/src/parser/read.kova', 'compiler/src/mir/allocate.kova'
        self.write('src/parser/read.kova', '')
        self.write('src/mir/allocate.kova', '')
        self.write('src/seam/read.kova', 'import compiler::parser')
        # Even drivers that only read recordings compile the whole seam module.
        self.write('src/seam/native_replay.kova', 'import compiler::mir')
        self.driver('recorded', 'import compiler::seam', 'via = []')
        self.driver('front', 'import compiler::seam', 'via = ["parser"]')
        self.driver('allocate', 'import compiler::mir', 'via = []')
        self.driver('parse', 'import compiler::parser', 'via = []')
        self.assertEqual(self.select(parser)[0], ['front', 'parse'])
        self.assertEqual(self.select(native)[0], ['allocate', 'front', 'recorded'])
        self.assertEqual(self.select(parser, native)[0], ['allocate', 'front', 'parse', 'recorded'])

    def test_direct_driver_edits_and_cross_driver_inputs(self):
        self.driver('fixture_consumer', 'import compiler::lower\n',
                    '[record]\nx = { source = "{dir}/../direct/input.kova" }\n')
        fixture = self.write('tests/direct/input.kova', '')
        self.assertEqual(self.select('compiler/tests/direct/input.kova'),
                         (['direct', 'fixture_consumer'], ['indirect', 'lower']))
        fixture.unlink()
        self.assertIsNone(self.select('compiler/tests/direct/input.kova'))

    def test_unknown_driver_inputs_only_force_that_driver(self):
        self.driver('generated', 'import compiler::lower\n', 'generate = ["{python}", "{dir}/generate.py"]\n')
        self.driver('unknown', 'import "something"\n')
        self.assertEqual(self.select('compiler/src/nested/checker/check.linux.kova'),
                         (['direct', 'generated', 'indirect', 'unknown'], ['lower']))

    def test_shared_inputs_removals_and_unrecognized_package_layout_run_all(self):
        for path in ('compiler/kova.toml', 'compiler/src/missing.kova', 'compiler/src/host/header.h',
                     'compiler/vendor/cache/src/main.kova',
                     'lib/std/std.kova', 'src/main.zig', 'tools/selfhost/receipts.py'):
            with self.subTest(path=path):
                self.assertIsNone(self.select('compiler/src/lower/lower.kova', path))
        self.write('src/middle/a.kova', 'import unsupported/path\n')
        self.assertIsNone(self.select('compiler/src/lower/lower.kova'))

    def test_module_selection_includes_deleted_sources_and_commands_not_other_packages(self):
        paths = ['compiler/src/nested/checker/check.linux.kova', 'compiler/src/nested/checker/a.test.kova',
                 'compiler/src/deleted.kova', 'compiler/cmd/tool/main.kova', 'tests/cases/a/main.kova',
                 'compiler/tests/lower/src/main.kova', 'compiler/src/host/host.c',
                 'compiler/src/lower/testdata/example.kova']
        self.assertEqual(routing.test_modules(paths), ['cmd/tool', 'src', 'src/host', 'src/lower', 'src/nested/checker'])

    def test_test_targets_do_not_include_unaffected_descendants(self):
        files = set(map(Path, ['src/root.test.kova', 'src/a/own.test.kova', 'src/a/sub/child.test.kova',
                               'src/a/unaffected/other.test.kova', 'src/b/other.test.kova']))
        modules = set(map(Path, ['src', 'src/a', 'src/a/sub']))
        self.assertEqual(routing.test_targets(files, modules),
                         list(map(Path, ['src/a/own.test.kova', 'src/a/sub', 'src/root.test.kova'])))
