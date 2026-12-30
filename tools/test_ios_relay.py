import unittest

from ios_relay import result


class SimulatorResult(unittest.TestCase):
    def test_requires_the_child_and_simctl_to_finish(self):
        self.assertEqual(result(b'startdone', 0, b''), 0)
        abort = b'Child process terminated with signal 6: Abort trap\n'
        self.assertEqual(result(b'start', 134, abort), 134)
        for receipt, code, output in [(b'', 0, b''), (b'startdon', 0, b''), (b'start', 134, abort[:-1]),
                                      (b'start', 137, b''), (b'startdone', 1, b'device unavailable'),
                                      (b'', 134, abort)]:
            with self.subTest(receipt=receipt, code=code), self.assertRaises(RuntimeError):
                result(receipt, code, output)
