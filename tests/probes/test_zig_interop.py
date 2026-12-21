"""Check the external consumer contract without requiring Zig in the Python suite."""

from contextlib import chdir, redirect_stdout
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import zig_interop as interop


class Interop(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.folder = root / 'libraries'
        with chdir(root):
            Path(interop.STATIC).write_bytes(b'archive')
            Path(interop.SHARED).write_bytes(b'shared')
            interop.export(self.folder, Path(sys.executable))
        self.digest = interop.digest(self.folder / 'manifest.json')
        self.enterContext(redirect_stdout(io.StringIO()))
        self.log = root / 'log'
        zig = root / 'zig'
        zig.write_text('''#!/bin/sh
set -eu
if [ "$1" = version ]; then exit 0; fi
echo "$*" >> "$LOG"
for arg do name=${arg#-femit-bin=}; done
if [ "$name" = "${OMIT:-}" ]; then exit 0; fi
printf '%s\\n' '#!/bin/sh' 'echo "ran $0" >> "$LOG"' '[ "$0" != "./${FAIL:-}" ]' > "$name"
chmod +x "$name"
''')
        zig.chmod(0o755)
        self.enterContext(patch.dict(os.environ, PATH=str(root) + os.pathsep + os.environ['PATH'], LOG=str(self.log)))

    def test_each_link_and_execution(self):
        interop.check(self.folder, self.digest)
        rows = [('host-zig', '')]
        if sys.platform == 'linux':
            rows.extend([('host-zig-ld', '-fno-lld '), ('host-lld', '-fllvm -flld ')])
        expected = []
        for name, flags in rows:
            expected.extend([f'build-exe {flags}host.zig {self.folder}/libunload.a -lc -lm -femit-bin={name}',
                             f'ran ./{name}'])
        expected.extend([f'build-exe host.zig {self.folder / interop.SHARED} -lc -rpath {self.folder} -femit-bin=host-zig-shared',
                         'ran ./host-zig-shared'])
        self.assertEqual(self.log.read_text().splitlines(), expected)

    def test_missing_output_and_failed_execution(self):
        with patch.dict(os.environ, OMIT='host-zig'), self.assertRaises(FileNotFoundError):
            interop.check(self.folder, self.digest)
        with patch.dict(os.environ, FAIL='host-zig-shared'), self.assertRaises(subprocess.CalledProcessError):
            interop.check(self.folder, self.digest)

    def test_reject_replaced_manifest_or_library_before_link(self):
        with self.assertRaisesRegex(ValueError, 'manifest'):
            interop.check(self.folder, '')
        (self.folder / interop.SHARED).write_bytes(b'wrong')
        with self.assertRaisesRegex(ValueError, 'libraries'):
            interop.check(self.folder, self.digest)
        self.assertFalse(self.log.exists())
