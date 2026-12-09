"""Checks for no_core_dumps; run with python3 -B tools/test_no_core_dumps.py."""

from pathlib import Path
import resource
import subprocess
import sys
import unittest

HERE = Path(__file__).resolve().parent

# Sets the limit, then reports whether a child that aborts dumped core.
ABORT = f'''
import os, sys
sys.path.insert(0, {str(HERE)!r})
from no_core_dumps import no_core_dumps
no_core_dumps()
child = os.fork()
if child == 0:
    os.abort()
_, status = os.waitpid(child, 0)
print(os.WIFSIGNALED(status), os.WCOREDUMP(status))
'''


# Sets the limit, then reports it: no abort, since at 0 the core handler would still run.
LIMIT = f'''
import resource, sys
sys.path.insert(0, {str(HERE)!r})
from no_core_dumps import no_core_dumps
no_core_dumps()
print(resource.getrlimit(resource.RLIMIT_CORE))
'''


def run(limit, script=ABORT):
    def start():
        resource.setrlimit(resource.RLIMIT_CORE, limit)
    return subprocess.run([sys.executable, '-B', '-c', script], preexec_fn=start,
                          capture_output=True, text=True, check=True).stdout


class NoCoreDumps(unittest.TestCase):
    def test_an_abort_dumps_no_core_whatever_the_limit_started_at(self):
        hard = resource.getrlimit(resource.RLIMIT_CORE)[1]
        for limit in ((0, hard), (hard, hard)):
            with self.subTest(limit=limit):
                self.assertEqual('True False\n', run(limit))

    def test_a_hard_limit_of_zero_is_kept(self):
        # A limit can't be raised from 0, so the program goes on with what it was given.
        self.assertEqual('(0, 0)\n', run((0, 0), LIMIT))


if __name__ == '__main__':
    unittest.main()
