import contextlib
import io
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from compare import Report, Skip, difference
from frontend import untidy
from oracle import collect, require_local_links


class FrontEnd(unittest.TestCase):
    def test_untidy_keeps_crlf_and_later_lines(self):
        self.assertEqual(untidy(b'fn main() {\r\n    print(" hi ")\r\n}\r\n'),
                         b'\r\n\r\n   fn main() {\r\n    print(" hi ")\r\n}\r\n')


class Compare(unittest.TestCase):
    def test_reports_first_difference_and_does_not_pass_empty_receipts(self):
        log = io.StringIO()
        report = Report('boundary')
        with contextlib.redirect_stdout(log):
            report.compare('same', {'stderr': b'OK'}, {'stderr': b'OK'})
            report.compare('changed', {'exit': 1, 'stdout': b'err'}, {'exit': 2, 'stdout': b'wrong'})
            report.compare('missing', {'exit': 0}, None)
            report.compare('empty', {}, {})
            report.compare('not applicable', Skip('no image'), Skip('no image'))
            self.assertFalse(report.finish())
            empty = Report('empty')
            self.assertFalse(empty.finish())
        self.assertIn('2 compared, 1 different, 2 unmatched, 1 skipped', log.getvalue())
        self.assertNotIn('wrong', log.getvalue())
        self.assertIn('row 2', difference(b'a\r\nb\r\n', b'a\r\nb\n'))

    def test_fixture_links_cannot_reach_uncopied_inputs(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp).resolve()
            link = root / 'input.h'
            link.symlink_to('local.h')
            require_local_links(root)
            for target in ('../outside.h', root / 'local.h'):
                link.unlink()
                link.symlink_to(target)
                with self.assertRaisesRegex(ValueError, 'leaves the copied tree'):
                    require_local_links(root)

    def test_fresh_paths_and_exact_artifacts(self):
        with tempfile.TemporaryDirectory() as tmp, patch.dict(os.environ, {'KOVA_INTERNAL_LAYOUT_SEED': '9'}):
            root = Path(tmp).resolve()

            def write(side):
                self.assertEqual(side.cwd, root / 'input')
                self.assertEqual(list(side.cwd.iterdir()), [])
                for name in ('HOME', 'TMPDIR', 'XDG_CACHE_HOME'):
                    self.assertEqual(list(Path(side.env[name]).iterdir()), [])
                    (Path(side.env[name]) / 'sentinel').touch()
                self.assertNotIn('KOVA_INTERNAL_LAYOUT_SEED', side.env)
                receipts = side.runtime / 'receipts'
                receipts.mkdir()
                (receipts / 'artifact').write_bytes(b'\x00' * 65536 + side.exe.name.encode())

            for exe in ('left', 'right'):
                collect(Path(exe), root, write, root / f'receipts-{exe}')
            left, right = root / 'receipts-left/artifact', root / 'receipts-right/artifact'
            self.assertEqual(difference(left, right), "byte 65536\n- b'left'\n+ b'right'")
            left.chmod(0o644)
            right.write_bytes(left.read_bytes())
            right.chmod(0o755)
            self.assertEqual(difference(left, right), 'mode\n- 0644\n+ 0755')
