import contextlib
import os
from pathlib import Path
import select
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

import baseline
from oracle import controls


ENTRY = 'a' * 40
WORKER = '''
from pathlib import Path
import sys
from baseline import locked_store, get, prune

root = Path(sys.argv[1])
entry, action = sys.argv[2:]
with locked_store(root) as (work, _):
    if action == 'evict':
        prune(root, root / 'incoming', 1)
        sys.exit(0)
    def build(stage):
        (stage / 'receipt').write_text(action)
        print('staged', flush=True)
        sys.stdin.readline()
    stored = get(root, entry, work / 'stage', {}, build)
    if action == 'read':
        sys.stdin.readline()
    print((stored / 'receipt').read_text(), flush=True)
'''


class Store(unittest.TestCase):
    def line(self, proc):
        self.assertTrue(select.select([proc.stdout], [], [], 10)[0], 'timed out waiting for worker')
        # The pipe is unbuffered so the next select sees any subsequent line.
        return proc.stdout.readline().decode().strip()

    def worker(self, stack, root, receipt):
        proc = subprocess.Popen([sys.executable, '-B', '-c', WORKER, root, ENTRY, receipt],
                                cwd=Path(baseline.__file__).parent,
                                stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        stack.enter_context(proc)
        stack.callback(proc.kill)
        return proc

    def test_waiter_reuses_publication_or_rebuilds_after_crash(self):
        for crash in (False, True):
            with self.subTest(crash=crash), tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack:
                root = Path(tmp)
                producer = self.worker(stack, root, 'first')
                self.assertIn('capture', self.line(producer))
                self.assertEqual(self.line(producer), 'staged')
                self.assertFalse((root / ENTRY).exists())
                waiter = self.worker(stack, root, 'second')
                self.assertIn('waiting', self.line(waiter))
                if crash:
                    producer.kill()
                    self.assertIn('capture', self.line(waiter))
                    self.assertEqual(self.line(waiter), 'staged')
                    waiter.stdin.close()
                    self.assertEqual(self.line(waiter), 'second')
                else:
                    producer.stdin.close()
                    self.assertIn('reuse', self.line(waiter))
                    self.assertEqual(self.line(waiter), 'first')
                self.assertEqual(waiter.wait(timeout=10), 0)
                self.assertFalse((root / 'work').exists())

    def test_evict_waits_until_reader_finishes(self):
        with tempfile.TemporaryDirectory() as tmp, contextlib.ExitStack() as stack:
            root = Path(tmp)
            with baseline.locked_store(root) as (work, _):
                baseline.get(root, ENTRY, work / 'stage', {}, lambda p: (p / 'receipt').write_text('saved'))
            reader = self.worker(stack, root, 'read')
            self.assertIn('reuse', self.line(reader))
            evictor = self.worker(stack, root, 'evict')
            self.assertIn('waiting', self.line(evictor))
            reader.stdin.close()
            self.assertEqual(self.line(reader), 'saved')
            self.assertEqual(evictor.wait(timeout=10), 0)
            self.assertFalse((root / ENTRY).exists())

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
