"""What tools/wasm_run.mjs gives a program and makes of its end."""

import json
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile
import unittest

from target_cases import node

RUNNER = Path(__file__).with_name('wasm_run.mjs')
TASKS = Path(__file__).parent.parent / 'lib/runtime/os/browser/tasks.mjs'
TRACE = Path(__file__).parent.parent / 'lib/runtime/os/browser/trace.mjs'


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

def vlq(n):
    """N as a source map writes it."""
    n = -n * 2 + 1 if n < 0 else n * 2
    out = ''
    while True:
        out += 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'[n & 31 | (32 if n > 31 else 0)]
        n >>= 5
        if not n:
            return out


def calls_module():
    """A module whose functions only call, its map, and where each call is.

    `f` calls itself in lines 3 and 4, calls JavaScript in line 5 and in line 6 a function of its own type by its
    address. `g`, of another type, calls `f` in line 8, `h` in line 9, by its address one of `f`'s type in line 10, and
    in a place that isn't known, `h`. `h` is `std`'s, and calls `f`. Function 0 is JavaScript's."""
    bodies = [(0, 'f', [('f', 3), ('f', 4), ('js', 5), (0, 6)]), (1, 'g', [('f', 8), ('h', 9), (0, 10), ('h', None)]),
              (1, None, [('f', None)])]
    number = {'js': 0, 'f': 1, 'g': 2, 'h': 3}
    code, places, at = bytes([len(bodies)]), [], {}
    start = 8 + 2 + 2 + 2 + len(bodies) + 2  # The sections before, and the head of the code's.
    for _, name, calls in bodies:
        body = b'\0'
        begin = start + len(code) + 1
        places.append((begin, name and 2, name))
        for callee, line in calls:
            here = begin + len(body)
            at[name, callee, line] = here
            places.append((here, line, name))
            body += bytes([0x11, callee, 0] if isinstance(callee, int) else [0x10, number[callee]])
        code += bytes([len(body) + 1]) + body + b'\x0b'
    imports = b'\2\1\1'  # Their count is all that is read.
    content = (b'\0asm\1\0\0\0' + imports + bytes([3, 1 + len(bodies), len(bodies), *(kind for kind, _, _ in bodies)])
               + bytes([10, len(code)]) + code)
    assert content.index(code) == start
    segments, last = [], [0, 0, 0, 0, 0]
    for offset, line, name in places:
        fields = [offset] if line is None else [offset, 1, line - 1, 4, 'fg'.index(name)]
        segments.append(''.join(vlq(new - old) for new, old in zip(fields, last)))
        last[:len(fields)] = fields
    return content, ','.join(segments), at


FILE = 'a at b#.kova'
CALLS, MAPPINGS, AT = calls_module()


def with_map(content, mappings):
    text = ('data:application/json,{"version":3,"sources":["b#.kova","a at b#.kova"],"names":["f","g"],"mappings":"'
            .replace('#', '%23') + mappings + '"}').encode()
    body = b'\x10sourceMappingURL' + bytes([len(text) & 127 | 128, len(text) >> 7]) + text
    return content + b'\0' + bytes([len(body) & 127 | 128, len(body) >> 7]) + body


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

    def traced(self, content, stack, said=''):
        """What trace.mjs makes of a stack, whose module is CONTENT."""
        program = (f'const {{trace}} = await import({json.dumps(TRACE.as_uri())});'
                   'const [file, stack, said] = JSON.parse(process.argv[1]);'
                   'process.stdout.write(trace({ stack }, Uint8Array.from(file), said));')
        ran = subprocess.run([node(), '--input-type=module', '-e', program, json.dumps([list(content), stack, said])],
                             capture_output=True, text=True, timeout=60)
        self.assertEqual((ran.returncode, ran.stderr), (0, ''))
        return ran.stdout

    def frames(self, form, *frames):
        """A browser's stack of FRAMES, the innermost first: calls of AT, or a line as it is."""
        index = {'f': 1, 'g': 2, None: 3}
        return ''.join((frame if isinstance(frame, str) else form.format(name=frame[0] or 'h', index=index[frame[0]],
                                                                         at=AT[frame])) + '\n' for frame in frames)

    def test_a_trace_from_each_browsers_stack(self):
        content = with_map(CALLS, MAPPINGS)
        said = f'panic: no at {FILE}:4:5\n'
        calls = (('f', 'f', 4), ('f', 'f', 3), (None, 'f', None), ('g', 'h', 9))
        exact = f'  in f {FILE}:4:5\n  in f {FILE}:3:5\n  … 1 frame in std\n  in g {FILE}:9:5\n'
        self.assertEqual(self.traced(content, 'RuntimeError: unreachable\n' + self.frames(
            '    at {name} (wasm://wasm/1:wasm-function[{index}]:{at:#x})', *calls, '    at go (a.js:1:2)'), said), exact)
        self.assertEqual(self.traced(content, self.frames(
            '{name}@http://h/a.js line 1 > WebAssembly.Module:wasm-function[{index}]:{at:#x}', *calls,
            'go@http://h/a.js:1:2'), said), exact)
        # Without a byte, a frame is known by what it calls.
        self.assertEqual(
            self.traced(content, self.frames('{name}@wasm-function[{index}]', *calls, 'go@http://h/a.js:1:2'), said),
            f'  in f {FILE}:4:5\n  in f {FILE}:3:5 or {FILE}:4:5 or {FILE}:6:5\n  … 1 frame in std\n'
            f'  in g {FILE}:9:5 or (unknown line)\n')

    def test_a_line_is_never_a_guess(self):
        content = with_map(CALLS, MAPPINGS)
        safari, chrome = '{name}@wasm-function[{index}]', '    at {name} (wasm://wasm/1:wasm-function[{index}]:{at:#x})'
        f, js = ('f', 'f', 3), 'go@http://h/a.js:1:2'
        # The innermost frame trapped by itself.
        self.assertEqual(self.traced(content, self.frames(safari, f, js)), '  in f (unknown line)\n')
        # A function that the pointer may lead to, and one that it can't, whose type is another.
        self.assertEqual(self.traced(content, self.frames(safari, f, ('g', 'f', 8), js)),
                         f'  in f (unknown line)\n  in g {FILE}:8:5 or {FILE}:10:5\n')
        self.assertEqual(self.traced(content, self.frames(safari, ('g', 'f', 8), f, js)),
                         '  in g (unknown line)\n  in f (unknown line)\n')
        # JavaScript that Kova called, by its name or a pointer.
        self.assertEqual(self.traced(content, self.frames(safari, js, f, js)), f'  in f {FILE}:5:5 or {FILE}:6:5\n')
        # A byte outside the function is of another module.
        self.assertEqual(self.traced(content, f'f@wasm-function[1]:{AT["g", "h", 9]:#x}\n{js}'), '')
        # A call that the map has no place for, and one that it doesn't have.
        self.assertEqual(self.traced(content, self.frames(chrome, ('g', 'h', None), js)), '  in g (unknown line)\n')
        self.assertEqual(self.traced(content, f'g@wasm-function[2]:{AT["g", "h", 9] + 1:#x}\n{js}'),
                         '  in g (unknown line)\n')
        # A stack that overflowed as the function was entered.
        self.assertEqual(self.traced(content, f'f@wasm-function[1]:{AT["f", "f", 3] - 1:#x}\n{js}'),
                         '  in f (unknown line)\n')
        # A stack whose outer frames the browser left out.
        self.assertEqual(self.traced(content, self.frames(chrome, f, f)),
                         f'  in f {FILE}:3:5 × 2\n  … the browser left out the rest\n')

    def test_a_trace_ends_where_a_task_starts(self):
        starts = b'\x14kova_native_task_run'
        names = b'\4name\1' + bytes([len(starts) + 5]) + b'\2\1\1f\3' + starts
        content = with_map(CALLS, MAPPINGS) + bytes([0, len(names)]) + names
        chrome = '    at {name} (wasm://wasm/1:wasm-function[{index}]:{at:#x})'
        self.assertEqual(self.traced(content, self.frames(chrome, ('f', 'f', 3), (None, 'f', None), ('g', 'h', 9))),
                         f'  in f {FILE}:3:5\n')

    def test_a_wait_where_the_browser_has_none_says_what_does(self):
        said = subprocess.run(
            [node(), '--input-type=module', '-e', f"""
delete WebAssembly.Suspending;
delete WebAssembly.promising;
const {{ Tasks }} = await import({json.dumps(TASKS.as_uri())});
const tasks = new Tasks();
// A program that never waits runs all the same.
console.log(await tasks.call({{ kova_page_task: () => 0, main: (x) => x + 1 }}, "main", 6));
await tasks.call({{ kova_page_task: () => 0, main: () => tasks.imports.suspend(1, 0) }}, "main")
    .catch((error) => console.log(error.message));"""], capture_output=True, text=True, timeout=60)
        self.assertRegex(said.stdout, r"\A7\nthis program waits, .* from Chrome 137, Firefox 153 or Safari 27 on has it\n\Z",
                         said.stderr)

    def test_no_trace_of_what_is_missing_or_damaged(self):
        stack = f'f@wasm-function[1]:{AT["f", "f", 3]:#x}\ngo@http://h/a.js:1:2'
        for content in (CALLS, with_map(CALLS, '!'), with_map(CALLS, 'AAAA'), CALLS[:-3], b''):
            self.assertEqual(self.traced(content, stack), '')
        self.assertEqual(self.traced(with_map(CALLS, MAPPINGS), 'Error'), '')


if __name__ == '__main__':
    unittest.main()
