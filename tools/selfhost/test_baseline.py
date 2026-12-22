import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import baseline
from oracle import controls


class Store(unittest.TestCase):
    def test_prune_counts_incoming_entry_and_keeps_newest(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            paths = [root / (str(i) * 40) for i in range(5)]
            for i, path in enumerate(paths):
                path.mkdir()
                os.utime(path, (i, i))
            unrelated = root / '.lock'
            unrelated.touch()
            baseline.prune(root, paths[0], 3)
            self.assertEqual(set(root.iterdir()), {paths[0], paths[3], paths[4], unrelated})

    def test_tool_replacement_and_pinned_controls_change_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'cc'
            path.write_bytes(b'old')
            stamp = path.stat()
            old = baseline.tool_files([(tmp, 1)])
            path.write_bytes(b'new')
            os.utime(path, ns=(stamp.st_atime_ns, stamp.st_mtime_ns))
            self.assertNotEqual(baseline.tool_files([(tmp, 1)]), old)
        with patch.dict(os.environ, {'PATH': '/bin', 'CC': 'cc', 'SDKROOT': '/sdk', 'HOME': '/elsewhere'}, clear=True):
            pinned = controls()
            with patch.dict(os.environ, {'KOVA_INTERNAL_LAYOUT_SEED': '9', 'SOURCE_DATE_EPOCH': '0',
                                         'GIT_NO_REPLACE_OBJECTS': '0', 'GIT_ATTR_NOSYSTEM': '0', 'PYTHONPATH': '/new'}):
                self.assertEqual(controls(), pinned)
            for key in ('PATH', 'CC', 'SDKROOT', 'CPATH', 'C_INCLUDE_PATH', 'LIBRARY_PATH', 'DEVELOPER_DIR',
                        'MACOSX_DEPLOYMENT_TARGET'):
                with self.subTest(key=key), patch.dict(os.environ, {key: '/new'}):
                    self.assertNotEqual(baseline.digest(controls()), baseline.digest(pinned))
