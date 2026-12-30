"""Checks for process_group; run with python3 -B tools/test_process_group.py."""

import os
import signal
import subprocess
import sys
import time
import unittest
from unittest.mock import MagicMock, patch

from process_group import signal_group


def group_child(code):
    return subprocess.Popen([sys.executable, '-c', code], start_new_session=True)


def wait_exited(child):
    """Waits until the child has exited, without reaping it."""
    deadline = time.monotonic() + 30
    while os.waitid(os.P_PID, child.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT) is None:
        if time.monotonic() > deadline:
            raise AssertionError('child did not exit')
        time.sleep(0.01)


class SignalGroup(unittest.TestCase):
    def test_signals_a_live_group(self):
        child = group_child('import time; time.sleep(60)')
        signal_group(child.pid, signal.SIGKILL)
        self.assertEqual(-signal.SIGKILL, child.wait(30))

    def test_group_of_an_exited_unreaped_child(self):
        # Linux signals the zombie and succeeds; macOS signals no one and fails with EPERM.
        child = group_child('pass')
        wait_exited(child)
        signal_group(child.pid, signal.SIGKILL)
        self.assertEqual(0, child.wait(30))

    def test_group_gone(self):
        child = group_child('pass')
        child.wait(30)
        signal_group(child.pid, signal.SIGKILL)

    def test_refuses_what_would_signal_every_process(self):
        with patch.object(os, 'killpg') as killpg:
            for group in (MagicMock().pid, True, -1, 0, 1):
                with self.subTest(group=group), self.assertRaises(ValueError):
                    signal_group(group, signal.SIGKILL)
        killpg.assert_not_called()

    def test_eperm_is_no_error(self):
        # What macOS's killpg does to a group of only exited, unreaped members.
        with patch.object(os, 'killpg', side_effect=PermissionError) as killpg:
            signal_group(12345, signal.SIGTERM)
        killpg.assert_called_once_with(12345, signal.SIGTERM)


if __name__ == '__main__':
    unittest.main()
