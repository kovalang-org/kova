"""Negative controls for the static link proof, without a compiler."""
from pathlib import Path
import runpy
import tempfile
import unittest
from unittest.mock import patch


PROBE = Path(__file__).resolve().parent / 'static-runtime'


class StaticRuntimeTests(unittest.TestCase):
    def test_live_definition_cannot_replace_standin_import(self):
        check = runpy.run_path(str(PROBE / 'check.py'))['check']
        executable = 'EXEC (Executable file)\n1: 00200000 4 FUNC GLOBAL DEFAULT 3 kova_start'
        private = '1: 00000000 4 FUNC LOCAL DEFAULT 3 kova_start'
        with patch('subprocess.check_output', side_effect=[executable, private]):
            with self.assertRaisesRegex(SystemExit, 'did not import .*kova_start'):
                check(Path('exit42'), Path('exit42.extract.tsv'))

    def test_extra_member_even_if_another_link_already_extracts_it(self):
        inventory = runpy.run_path(str(PROBE / 'inventory.py'))['input_inventory']
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            logs = []
            for name in ('exit42', 'tasks', 'child_panic', 'floats', 'numeric_dns', 'process'):
                log = root / f'{name}.extract.tsv'
                log.write_text('reference\textracted\tsymbol\n'
                               f'standin.o\t{root}/libkova-runtime-dev.a(object.o)\tkova_start\n'
                               f'crt1.o\t{root}/libc.a(start.o)\t__libc_start_main\n')
                logs.append(str(log))
            extra = f'standin.o\t{root}/libkova-std.a(sin.o)\tkova_math_sin\n'
            with (root / 'floats.extract.tsv').open('a') as f:
                f.write(extra)
            (root / 'new').mkdir()
            changed = root / 'new/exit42.extract.tsv'
            changed.write_text(Path(logs[0]).read_text() + extra)
            with self.assertRaisesRegex(SystemExit, 'exit42.*extra .*sin.o'):
                inventory(root, [str(changed), *logs[1:]], logs)
            with self.assertRaisesRegex(SystemExit, 'expected six dev extraction maps'):
                inventory(root, [logs[1], *logs[1:]], logs)
