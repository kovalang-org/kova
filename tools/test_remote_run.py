import fcntl
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

import remote_run as rr


class HeavyQueue(unittest.TestCase):
    """The Mac's queue for heavy runs, with flock's locks as on the Mac: each open file holds its own."""

    def test_a_first_run_goes_ahead_of_a_waiting_one_but_not_a_running_one(self):
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp:
            runs, order, said = Path(tmp), [], []
            waiting = {'the Mac: in use by running': threading.Event()}

            def say(message):
                said.append(message)
                for start, event in waiting.items():
                    if message.startswith('waiting for ' + start):
                        event.set()

            def run(name, first):
                with rr.heavy(runs, name, first):
                    order.append(name)

            with patch.object(rr, 'say', say):
                running = rr.heavy(runs, 'running', False)
                later = threading.Thread(target=run, args=('later', False))
                later.start()
                self.assertTrue(waiting['the Mac: in use by running'].wait(10))
                first = threading.Thread(target=run, args=('first', True))
                first.start()
                # The first run waits holding first.lock.
                with open(runs / 'first.lock') as ahead:
                    for _ in range(1000):
                        try:
                            fcntl.flock(ahead, fcntl.LOCK_SH | fcntl.LOCK_NB)
                            fcntl.flock(ahead, fcntl.LOCK_UN)
                            threading.Event().wait(0.01)
                        except BlockingIOError:
                            break
                    else:
                        self.fail('the first run never queued')
                self.assertEqual(order, [])  # the running one isn't preempted
                running.close()
                first.join(10)
                later.join(10)
            self.assertEqual(order, ['first', 'later'])
            self.assertTrue(any(m.startswith('waiting for the Mac') for m in said))

    def test_a_free_mac_takes_any_run_at_once(self):
        with tempfile.TemporaryDirectory(dir='/var/tmp') as tmp, patch.object(rr, 'say') as say:
            for first in (False, True):
                rr.heavy(Path(tmp), 'run', first).close()
            say.assert_not_called()


class Stop(unittest.TestCase):
    def test_a_group_of_only_exited_members_is_stopped(self):
        # macOS's killpg of a group whose members have all exited, unreaped, fails with EPERM.
        child = subprocess.Popen([sys.executable, '-c', 'pass'], start_new_session=True)
        with patch.object(rr.os, 'killpg', side_effect=PermissionError) as killpg:
            rr.stop(child)
        self.assertEqual(2, killpg.call_count)  # TERM, then KILL
        self.assertEqual(0, child.wait(30))


if __name__ == '__main__':
    unittest.main()
