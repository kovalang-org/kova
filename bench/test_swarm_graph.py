"""The generated program's edits (graph.py) each change the checksum its binary prints, so the swarm's output check
catches a binary built from an earlier version."""

from pathlib import Path
import sys
import unittest
from unittest import mock

sys.path.append(str(Path(__file__).resolve().parent / 'build_compare'))
from graph import SIZES, Graph  # noqa: E402


class ChecksumTest(unittest.TestCase):
    def test_every_edit_changes_the_checksum(self):
        # task_edits refuses an edit that keeps the checksum (below).
        for size in SIZES:
            graph = Graph.seeded(size, 1611)
            for task in range(8):
                with self.subTest(size=size, task=task):
                    self.assertEqual(len(graph.task_edits(task)), 20)

    def test_an_edit_that_keeps_the_checksum_is_refused(self):
        with mock.patch.object(Graph, 'checksum', lambda self: 1):
            with self.assertRaisesRegex(ValueError, 'edit 1 .* leaves the checksum 1'):
                Graph.seeded('1k', 1611).task_edits(0)


if __name__ == '__main__':
    unittest.main()
