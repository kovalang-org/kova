"""Exercise the host queue without touching the shared queue or slice."""

from contextlib import ExitStack
import os
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest

from check_heavy import check


class HeavyTest(unittest.TestCase):
    def test_private_queue(self):
        if not os.sched_getaffinity(0) - {5}:
            self.skipTest('needs a CPU other than the live timing CPU')
        if os.environ.get('KOVA_HEAVY_QUEUE_TEST') == 'routed':
            self.skipTest("test.py fast runs it as its heavy-queue step, after a change to the queue")
        with TemporaryDirectory(prefix='kova-heavy-check.', dir=os.environ.get('TMPDIR', '/var/tmp')) as root:
            with ExitStack() as children:
                check(Path(root), children)

