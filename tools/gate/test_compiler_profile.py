"""A stale profile must fail before producing a compiler."""
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import compiler_profile as profile


class CompilerProfile(unittest.TestCase):
    def setUp(self):
        self.work = Path(self.enterContext(tempfile.TemporaryDirectory()))

    def test_pinned_tools(self):
        with patch('shutil.which', return_value='/bin/tool'), patch('subprocess.check_output') as version:
            for name, prefix in [('clang', 'clang'), ('llvm-profdata', 'LLVM'), ('llvm-objcopy', 'LLVM')]:
                version.return_value = f'{prefix} version {profile.LLVM_VERSION} (build)\n'
                self.assertEqual(profile.llvm_tool(name), '/bin/tool')
                version.return_value = version.return_value.replace(profile.LLVM_VERSION, '21.1.0')
                with self.assertRaisesRegex(ValueError, f'expected {name}'):
                    profile.llvm_tool(name)

    def test_manifest_profile_and_source(self):
        data = self.work / 'compiler.profdata'
        data.write_bytes(b'counts')
        manifest = self.work / 'profile.json'
        manifest.write_text(json.dumps(dict(profile=profile.digest(data), source='old', ir='ir')))
        pin = profile.digest(manifest)
        for i, reason in enumerate(('wrong profile manifest', 'training source differs', 'wrong profile')):
            if i == 2:
                data.write_bytes(b'changed')
            with patch.object(sys, 'argv', ['profile', 'native', str(self.work / str(i)), '--use',
                                            str(manifest), pin if i else 'wrong']):
                with self.assertRaisesRegex(ValueError, reason):
                    profile.main()

    def test_ir_checked_before_clang(self):
        ir = self.work / 'input.ll'
        ir.write_bytes(b'training')
        obj = self.work / 'output.o'
        wrapper = profile.clang_wrapper(self.work, 'true', expected_ir=profile.digest(ir))
        args = [wrapper, '-c', ir, '-o', obj]
        obj.touch()
        subprocess.run(args, check=True)
        (self.work / 'core.o').unlink()
        ir.write_bytes(b'changed')
        result = subprocess.run(args, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('training IR differs', result.stderr)
        self.assertFalse((self.work / 'core.o').exists())
