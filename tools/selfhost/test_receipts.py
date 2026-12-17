from pathlib import Path
import tempfile
import unittest

from receipts import JOBS, memory_jobs


class ReceiptWorkers(unittest.TestCase):
    def test_memory_budget_bounds_workers_without_refusing_a_run(self):
        info = Path(self.enterContext(tempfile.TemporaryDirectory())) / 'meminfo'
        self.assertEqual(memory_jobs(info), JOBS)
        for gib, jobs in ((0, 1), (2, 1), (4, 2), (30, JOBS)):
            with self.subTest(gib=gib):
                info.write_text(f'MemTotal:      31457280 kB\nMemAvailable:  {gib * 1024 * 1024} kB\n')
                self.assertEqual(memory_jobs(info), jobs)
