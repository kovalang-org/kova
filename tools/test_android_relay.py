import unittest

from android_relay import result


class DeviceResult(unittest.TestCase):
    def test_status_is_separate_from_binary_output_and_panic(self):
        self.assertEqual(result(b'abc', b'a\0bnote\0' b'143 3 3 4 end'), (143, b'a\0b', b'note'))

    def test_cut_output_status_or_failed_launch_is_not_a_program_result(self):
        for footer in (b'', b'1', b'1 2 3 0 en', b'0 3 3 0 end', b'0 2 4 0 end', b'0 2 3 1 end',
                       b'127 2 3 0 end', b'137 2 3 0 end', b'256 2 3 0 end'):
            with self.subTest(footer=footer), self.assertRaises(RuntimeError):
                result(b'ok', b'err\0' + footer)
