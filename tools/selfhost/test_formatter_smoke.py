import contextlib
import io
from pathlib import Path
from subprocess import CompletedProcess
import tempfile
import unittest

from compare import Skip
import formatter_smoke as smoke
import frontend


class FormatterSmoke(unittest.TestCase):
    def observe(self, fault=None):
        calls = [[] for _ in smoke.SMOKE]

        def run(source, *, cwd, program):
            i = int(cwd.name)
            calls[i].append((cwd / source).read_bytes())
            output = smoke.VECTORS[i][1]
            if output is None:
                if fault == 'rewrite':
                    (cwd / source).write_bytes(b'')
                return CompletedProcess([], 1, b'partial' if fault == 'stdout' else b'', smoke.SYNTAX[calls[i][0]])
            if fault == 'unstable' and i == 0 and len(calls[i]) == 3:
                output += b'\n'
            return CompletedProcess([], 0, output, b'')

        with tempfile.TemporaryDirectory() as folder:
            rows = frontend.observe(run, Path(folder), smoke.SMOKE, 'formatter')
        for i, (source, canonical) in enumerate(smoke.VECTORS):
            self.assertEqual(calls[i], [source] if canonical is None else [source, b'\n\n   ' + source, canonical])
        return rows

    def test_exact_observations(self):
        rows = self.observe()
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertTrue(smoke.check(rows))
            for field, value in [('source', b'wrong'), ('exit', 2), ('diagnostics', b'wrong')]:
                with self.subTest(field=field):
                    key = (2 if field != 'source' else 0, 'original')
                    self.assertFalse(smoke.check(rows | {key: rows[key] | {field: value}}))
            self.assertFalse(smoke.check(self.observe('stdout')))
            self.assertFalse(smoke.check(self.observe('rewrite')))
            self.assertFalse(smoke.check(rows | {(0, 'untidy'): Skip('original rejected by parser/formatter')}))
            self.assertFalse(smoke.check(rows | {(2, 'untidy'): Skip('unexplained')}))
            self.assertFalse(smoke.check(rows | {(len(smoke.SMOKE), 'original'): rows[0, 'original']}))
            for key in rows:
                incomplete = rows.copy()
                del incomplete[key]
                self.assertFalse(smoke.check(incomplete))

    def test_non_idempotent_formatter(self):
        with self.assertRaisesRegex(ValueError, 'changed its result on the second pass'):
            self.observe('unstable')
