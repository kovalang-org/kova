"""The output shapes repo tools rely on, independent of test detail wording."""

import ast
from pathlib import Path
import re
from tempfile import TemporaryDirectory
import unittest

from kova_output import (blockers, comparable_test_output, diagnostic_codes, executable_path,
                         published_paths, replay_commands, selected_test_fragments, summary, target_refusal, test_counts,
                         test_report, without_package_banner, TARGET_LIMITS)

ROOT = Path(__file__).resolve().parents[1]


def zig_string_pairs(source, name):
    """The rows of `const <name> = [_][2][]const u8{ .{ "a", "b" }, ... };` in Zig source, in any layout or with
    comments. Anything else in the table (a `++`, a name) raises, so a row this can't read is never skipped."""
    start = re.search(rf'\bconst {name}\s*=\s*\[_\]\[2\]\[\]const u8\s*\{{', source)
    if start is None:
        raise ValueError(f'no `const {name} = [_][2][]const u8{{` table')
    tokens = (m[0] for m in re.finditer(r'"(?:[^"\\\n]|\\.)*"|//[^\n]*|\.\{|[{},;]|\S+', source[start.end():])
              if not m[0].startswith('//'))
    rows, row = [], None
    for token in tokens:
        if token == ',':
            continue
        if token == '.{' and row is None:
            row = []
        elif token.startswith('"') and row is not None and len(row) < 2:
            row.append(ast.literal_eval(token))
        elif token == '}' and row is not None and len(row) == 2:
            rows.append(tuple(row))
            row = None
        elif token == '}' and row is None and next(tokens, None) == ';':
            return tuple(rows)
        else:
            raise ValueError(f'`{name}`: unexpected `{token}`')
    raise ValueError(f'`{name}` has no end')


class OutputContract(unittest.TestCase):
    def test_failure_details_are_opaque_and_replay_is_not_a_detail(self):
        out = (b'FAIL  src/example.test.kova "a name with "quotes""\n'
               b'      an error left the test through the `try` at src/example.test.kova:2:5\n'
               b'      error trace:\n'
               b'        src/example.test.kova:1:12 in leaf (returned)\n'
               b'        src/example.test.kova:2:5 in a name with quotes (try)\n'
               b'      0 tests: 0 passed, 0 failed\n'
               b"    replay: 'local kova' test --name=example src/example.test.kova\n"
               b'1 of 5 tests (/path with (parentheses)): 0 passed, 1 failed\n')
        counts, (row,) = test_report(out)
        self.assertEqual((1, 5, 0, 1), (counts.total, counts.eligible, counts.passed, counts.failed))
        self.assertEqual(('FAIL', 'src/example.test.kova', 'a name with "quotes"'), (row.status, row.file, row.name))
        self.assertEqual(5, len(row.details))
        self.assertEqual(["'local kova' test --name=example src/example.test.kova"], replay_commands(out))
        compared = comparable_test_output(out, scopes=True)
        self.assertNotIn(b'    replay: ', compared)
        self.assertIn(b'        src/example.test.kova:1:12 in leaf (returned)', compared)
        release = comparable_test_output(out, error_traces=False)
        self.assertNotIn(b'error trace:', release)
        self.assertIn(b'      0 tests: 0 passed, 0 failed', release)
        self.assertTrue(compared.endswith(b'1 of 5 tests: 0 passed, 1 failed\n'))

    def test_cached_is_a_pass_and_count_mismatch_is_not_a_report(self):
        out = 'typed  one.test.kova\ncached  one.test.kova "example"\n1 test: 1 passed, 0 failed, 1 cached\n'
        self.assertTrue(test_counts(out, 1, cached=1))
        self.assertIsNotNone(test_report(out))
        self.assertIsNone(test_report(out.replace('cached  ', 'pass  ')))
        self.assertIsNone(test_report(out + 'unexpected footer\n'))
        self.assertIsNone(test_report(out.replace('typed  ', 'unexpected  ')))
        self.assertIsNone(summary('1 of 0 tests (foo): 1 passed\n'))

    def test_warnings_before_the_rows_are_framed_by_their_count(self):
        warning = ('p.test.kova:5:4: warning[unused-function]: nothing in the module calls `f`\n'
                   '    fn f() {\n       ^\n  fix: remove it, or call it\n\n')
        rows = 'pass  p.test.kova "p"\n1 test: 1 passed, 0 failed\n'
        self.assertIsNotNone(test_report('typed  p.test.kova\n' + warning * 2 + '2 warnings\n' + rows))
        self.assertIsNotNone(test_report(warning + '1 warning\n' + rows))
        self.assertIsNone(test_report(warning * 2 + '1 warning\n' + rows))
        self.assertIsNone(test_report(warning + rows))
        self.assertIsNone(test_report(warning + warning.replace('warning[', 'error[') + '2 warnings\n' + rows))
        self.assertIsNone(summary('2 tests: 0 passed, 1 failed\n'))

    def test_codes_and_blockers_ignore_prose_and_keep_labels(self):
        self.assertEqual({'moved'}, diagnostic_codes(
            'a path:1:2: error[moved]: already gone\n'
            '  fix: prints error[other]\n'
            '      child:1:2: error[fake]: test output\n'
            'a path:4:5: warning[unused]: can be dropped\n', 'error'))
        self.assertEqual([('shape', 'file.test.kova "x"')], blockers(
            'file.test.kova:3:4: native test blocked in one: shape\tfile.test.kova "x"\n'
            'native build blocked: other shape\n', 'test'))

    def test_selected_fragments_note_leaves_remaining_stderr(self):
        self.assertEqual((42, b'other diagnostics\n'), selected_test_fragments(
            b'native selected test: 42 emitted fragments\nother diagnostics\n'))
        self.assertEqual((None, 'an ordinary error'), selected_test_fragments('an ordinary error'))

    def test_build_paths_and_banner(self):
        with TemporaryDirectory(dir='/var/tmp') as tmp:
            root = Path(tmp)
            pkg = root / 'pkg'
            pkg.mkdir()
            (pkg / 'kova.toml').touch()
            out = root / 'with spaces'
            out.touch()
            out.chmod(0o700)
            self.assertEqual([], published_paths(b'', root))
            self.assertEqual(out, executable_path(b'with spaces\n', root))
            self.assertEqual([out, root / 'second'], published_paths('with spaces\nsecond\n', root))
            for broken in ('', 'with spaces', '/absolute\n', 'with spaces\n\n', 'with spaces\nsecond\n'):
                with self.subTest(broken=broken), self.assertRaises(ValueError):
                    executable_path(broken, root)
            first = f'package pkg at {pkg}\n'.encode()
            self.assertEqual(b'more diagnostics\n', without_package_banner(first + b'more diagnostics\n', 'pkg', root))
            self.assertEqual(first, without_package_banner(first, '.', pkg))

    def test_target_refusal_is_the_case_runners_rule(self):
        # The examples of `test targetRefusal` in src/cases/actions.zig, and its table while the file is here.
        if (frozen := ROOT / 'src/cases/actions.zig').is_file():
            self.assertEqual(TARGET_LIMITS, zig_string_pairs(frozen.read_text(), 'target_limits'))
        self.assertEqual((('a', ''), ('b "}', 'c')),
                         zig_string_pairs('const t = [_][2][]const u8{.{ "a", "" }, // x\n.{\n"b \\"}", "c" }};', 't'))
        for bad in ('.{ "a" ++ "b", "" }', '.{ "a" }', '.{ "a", "b", "c" }', 'x'):
            with self.assertRaises(ValueError):
                zig_string_pairs(f'const t = [_][2][]const u8{{ {bad}, }};', 't')
        gap = "error[not-supported]: `main` uses floats, which the compiler doesn't build for linux-arm64 yet"
        self.assertEqual(gap, target_refusal(1, 'warning: x\n' + gap + '\n1 error\n'))
        header = "c.h:2:10: error[c-header]: 'stdlib.h' not found"
        self.assertEqual(header, target_refusal(1, header + '\nsrc/main.kova:21:13: error[handle-pointer]: x\n'))
        # Another first error, even before a limit; no error; a crash.
        self.assertIsNone(target_refusal(1, 'src/main.kova:3:5: error[type-mismatch]: x\n' + gap + '\n'))
        self.assertIsNone(target_refusal(1, 'error[native-link]: x\n'))
        self.assertIsNone(target_refusal(1, "c.h:3:1: error[c-header]: expected ';' after declaration\n"))
        self.assertIsNone(target_refusal(1, 'error: no `kova.toml` at or above `.`\n'))
        self.assertIsNone(target_refusal(134, gap))
        self.assertIsNone(target_refusal(-11, gap))


if __name__ == '__main__':
    unittest.main()
