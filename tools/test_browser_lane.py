"""The lane of a page's programs: a machine or a browser that can't run them fails it, and says why."""
from contextlib import redirect_stdout
import io
from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import browser
import browser_lane


class BrowserLane(unittest.TestCase):
    def test_a_missing_tool_fails_the_lane_by_name(self):
        for tool in ('node', 'firefox', 'emcc'):
            def which(name, tool=tool, **_):
                return None if name == tool else f'/bin/{name}'
            for sampled in (True, False):
                with self.subTest(tool=tool, sampled=sampled), patch('shutil.which', which), redirect_stdout(io.StringIO()) as said:
                    self.assertEqual(browser_lane.main('kova', 'report', sampled), 1)
                    self.assertEqual(said.getvalue(), f'FAIL: browser-wasm: this machine lacks {tool}\n')

    def test_cleanup_does_not_follow_a_replaced_profile(self):
        with TemporaryDirectory(dir='/tmp') as tmp:
            moved = Path(tmp) / 'moved'
            with browser.private_profile() as profile:
                path = Path(profile)
                path.rename(moved)
                path.mkdir()
                self.addCleanup(path.rmdir)
                sentinel = path / 'keep'
                sentinel.touch()
                self.addCleanup(sentinel.unlink)
                (moved / 'link').symlink_to(path)
            self.assertTrue(sentinel.exists())
            self.assertEqual(list(moved.iterdir()), [])

    def test_a_browser_that_ends_early_fails_with_what_it_said(self):
        with TemporaryDirectory() as tmp:
            program = Path(tmp) / 'browser'
            program.write_text('#!/bin/sh\necho no sandbox >&2\nexit 3\n')
            program.chmod(0o755)
            with self.assertRaisesRegex(browser.Failed, 'chrome ended with status 3: no sandbox'):
                browser.run(str(program), 'chrome', {}, '', 60)
            program.write_text('#!/bin/sh\necho "V8 process OOM (StackMemory::StackSegment)" >&2\nexec sleep 60\n')
            with self.assertRaisesRegex(browser.Failed, 'chrome ran out of memory: V8 process OOM'):
                browser.run(str(program), 'chrome', {}, '', 5)
            program.write_text('#!/bin/sh\nexec sleep 60\n')
            with self.assertRaisesRegex(browser.Failed, 'chrome gave nothing in 1 s\nit never asked for the page'):
                browser.run(str(program), 'chrome', {}, '', 1)
