"""What tools/wasm_run.mjs gives a program and makes of its end."""

from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import unittest

from target_cases import node

RUNNER = Path(__file__).with_name('wasm_run.mjs')


def module(body, name=b'main'):
    """A module of one function (i32, i32) -> i32, exported as `name`, over 2 pages of memory."""
    def section(kind, content):
        return bytes([kind, len(content)]) + content

    code = b'\0' + body + b'\x0b'
    return (b'\0asm\1\0\0\0' + section(1, b'\1\x60\2\x7f\x7f\1\x7f') + section(3, b'\1\0') + section(5, b'\1\0\2')
            + section(7, b'\2' + bytes([len(name)]) + name + b'\0\0' + b'\6memory\2\0')
            + section(10, bytes([1, len(code)]) + code))


# argv[argc - 1][0]
LAST = module(b'\x20\1\x20\0\x41\4\x6c\x6a\x41\4\x6b\x28\2\0\x2d\0\0')


@unittest.skipUnless(shutil.which('node'), 'no node on the PATH')
class WasmRun(unittest.TestCase):
    def run_module(self, content, *args):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'program'
            path.write_bytes(content)
            return subprocess.run([node(), RUNNER, path, *args], capture_output=True, text=True, timeout=60)

    def test_arguments_and_exit_status(self):
        self.assertEqual(self.run_module(LAST).returncode, ord('p'))  # The program's name.
        self.assertEqual(self.run_module(LAST, 'a b', 'é').returncode, 0xc3)
        self.assertEqual(self.run_module(LAST, '').returncode, 0)
        self.assertEqual(self.run_module(module(b'\x41\x7f')).returncode, 255)

    def test_a_trap_ends_as_a_native_abort(self):
        ran = self.run_module(module(b'\0'))
        self.assertEqual((ran.returncode, ran.stdout), (-signal.SIGABRT, ''))
        self.assertIn('unreachable', ran.stderr)

    def test_a_stack_that_overflowed_is_named(self):
        ran = self.run_module(module(b'\x41\x7f\x28\2\0'))  # Reads at the end of 4 GiB, as below address 0.
        self.assertEqual((ran.returncode, ran.stdout), (-signal.SIGABRT, ''))
        self.assertIn('the stack overflowed', ran.stderr)

    def test_what_is_no_program_is_refused(self):
        for content, why in ((b'\x7fELF', 'expected magic word'), (module(b'\x41\0', b'other'), 'no `main`')):
            ran = self.run_module(content)
            self.assertEqual(ran.returncode, 2)
            self.assertIn(why, ran.stderr)


if __name__ == '__main__':
    unittest.main()
