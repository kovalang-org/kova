"""Controls for the native CLI failure transcript."""

from subprocess import CompletedProcess
import unittest

from cli_smoke import check_failure


class ScopedFailure(unittest.TestCase):
    def test_only_the_selected_failure_with_one_replay(self):
        output = b'''FAIL  src/smoke.test.kova "fails"
      an error left the test through the `try` at src/smoke.test.kova:16:5: Failure.Boom
      error trace:
        src/smoke.test.kova:8:12 in leaf (returned)
        src/smoke.test.kova:12:5 in middle (try)
        src/smoke.test.kova:16:5 in fails (try)
    replay: kova test --name='fails' fixture/src/smoke.test.kova
1 of 2 tests (/fixture): 0 passed, 1 failed
'''
        last_site, replay = output.splitlines(keepends=True)[-3:-1]
        check_failure(CompletedProcess([], 1, output, b''))
        for before, after in [(b'12:5', b'13:5'), (b'Failure.Boom', b'Failure.Other'),
                              (b'"fails"', b'"not selected"'), (b'1 of 2', b'1 of 3'),
                              (replay, b''), (replay, replay * 2), (b'FAIL', b'pass'),
                              (last_site + replay, replay + last_site)]:
            with self.subTest(after=after), self.assertRaises(AssertionError):
                check_failure(CompletedProcess([], 1, output.replace(before, after), b''))
        for status, stderr in [(0, b''), (2, b''), (1, b'warning')]:
            with self.subTest(status=status, stderr=stderr), self.assertRaises(AssertionError):
                check_failure(CompletedProcess([], status, output, stderr))
