from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

import receipts
from receipts import JOBS, memory_jobs


class ReceiptWorkers(unittest.TestCase):
    def test_memory_budget_bounds_workers_without_refusing_a_run(self):
        info = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'meminfo'
        self.assertEqual(memory_jobs(info), JOBS)
        for gib, jobs in ((0, 1), (2, 1), (4, 2), (30, JOBS)):
            with self.subTest(gib=gib):
                info.write_text(f'MemTotal:      31457280 kB\nMemAvailable:  {gib * 1024 * 1024} kB\n')
                self.assertEqual(memory_jobs(info), jobs)


class ReceiptHosts(unittest.TestCase):
    def test_explicit_selection_builds_only_on_the_declared_host(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        declaration = root / 'tests/scoped/receipt.toml'
        declaration.parent.mkdir(parents=True)
        declaration.write_text('host = "linux-x86_64"\nargv = ["receipt"]\n')
        for host in ('linux-x86_64', 'linux-arm64', 'macos-arm64', None):
            with self.subTest(host=host):
                argv = ['receipts.py', 'kova', str(root), str(root / 'out'), str(root / f'run-{host}'),
                        '--driver=scoped']
                output = StringIO()
                with (patch.object(sys, 'argv', argv), patch.object(receipts, 'host_target', return_value=host),
                      patch.object(receipts, 'run', return_value='ran\n') as run, redirect_stdout(output)):
                    receipts.main()
                if host == 'linux-x86_64':
                    self.assertEqual(run.call_count, 2)  # build and compare
                    self.assertEqual(output.getvalue(), 'ran\n')
                else:
                    run.assert_not_called()
                    self.assertIn(f'not applicable on {host or "this host"} (requires linux-x86_64)', output.getvalue())
