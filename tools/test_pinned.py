"""pinned.py against a server on this machine: a passing error is tried again, a wrong file never kept."""

import contextlib
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import io
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from unittest.mock import patch

import pinned

BODY = b'the pinned file\n'
SHA256 = hashlib.sha256(BODY).hexdigest()


class Fetch(unittest.TestCase):
    def setUp(self):
        self.answers, self.asked = [], 0  # the statuses to come, 200 after them
        test = self

        class Handler(BaseHTTPRequestHandler):
            def do_GET(self):
                test.asked += 1
                status = test.answers.pop(0) if test.answers else 200
                body = BODY if status == 200 else b'busy'
                self.send_response(status)
                self.send_header('Content-Length', str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args):
                pass

        server = HTTPServer(('127.0.0.1', 0), Handler)
        self.addCleanup(server.server_close)
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        self.addCleanup(thread.join)
        self.addCleanup(server.shutdown)
        self.url = f'http://127.0.0.1:{server.server_port}/file'
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.path = Path(folder.name) / 'cache/file'
        quiet = contextlib.redirect_stderr(io.StringIO())
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)

    def left(self):
        return [path.name for path in self.path.parent.iterdir()]

    def test_a_passing_503_is_tried_again_and_a_kept_file_is_not_fetched(self):
        self.answers = [503, 503]
        self.assertEqual(pinned.fetch(self.url, SHA256, self.path).read_bytes(), BODY)
        self.assertEqual(self.asked, 3)
        pinned.fetch(self.url, SHA256, self.path)
        self.assertEqual(self.asked, 3)
        self.assertEqual(self.left(), ['file'])

    def test_a_lasting_503_fails_and_leaves_nothing(self):
        self.answers = [503] * 100
        with patch.object(pinned, 'RETRIES', 2), self.assertRaisesRegex(pinned.Failed, 'did not download'):
            pinned.fetch(self.url, SHA256, self.path)
        self.assertEqual(self.asked, 3)
        self.assertEqual(self.left(), [])

    def test_a_404_is_not_tried_again(self):
        self.answers = [404]
        with self.assertRaisesRegex(pinned.Failed, 'HTTP status 404'):
            pinned.fetch(self.url, SHA256, self.path)
        self.assertEqual(self.asked, 1)
        self.assertEqual(self.left(), [])

    def test_a_wrong_file_is_not_kept_nor_fetched_again(self):
        with self.assertRaisesRegex(pinned.Failed, 'not the pinned'):
            pinned.fetch(self.url, '0' * 64, self.path)
        self.assertEqual(self.asked, 1)
        self.assertEqual(self.left(), [])

    def test_a_damaged_kept_file_is_replaced(self):
        self.path.parent.mkdir()
        self.path.write_bytes(BODY[:4])
        pinned.fetch(self.url, SHA256, self.path)
        self.assertEqual(self.path.read_bytes(), BODY)

    def test_the_command_takes_a_file_a_line_and_stops_at_a_wrong_one(self):
        spaced = self.path.with_name('a file')

        def run(lines):
            return subprocess.run([sys.executable, pinned.__file__], input=lines, text=True, capture_output=True)

        ran = run(f'{SHA256}  {self.url}  {self.path}\n\n{SHA256} {self.url} {spaced}\n')
        self.assertEqual(ran.returncode, 0, ran.stderr)
        self.assertEqual((self.path.read_bytes(), spaced.read_bytes()), (BODY, BODY))
        ran = run(f'{"0" * 64} {self.url} {self.path}-wrong\n')
        self.assertEqual(ran.returncode, 1)
        self.assertIn('pinned.py: ', ran.stderr)
        self.assertCountEqual(self.left(), ['file', 'a file'])


if __name__ == '__main__':
    unittest.main()
