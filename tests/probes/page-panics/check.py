"""check.py KOVA SCRATCH dev|release WASM_RUN: builds a program per panic and compares the line it prints."""
import subprocess
import sys
from pathlib import Path

kova, scratch, mode, runner = sys.argv[1:]
work = Path(scratch)
flags = [] if mode == 'dev' else ['--release']

# Each name, `main`'s statements and the panic, whose place is that of `@`.
PANICS = [
    ('message', '    @panic("stop")', 'stop'),
    ('dynamic', '    @panic("${n} is too many")', '3 is too many'),
    ('index', '    n = usize(xs@[n])', 'index 3 is out of range for a length of 3'),
    ('slice', '    n = xs@[..<(n + 1)].len()', 'slice [..<4] is out of range for a length of 3'),
    ('order', '    n = usize(@u32.from_little_endian(xs))', 'byte-order read needs exactly 4 bytes, got 3'),
    ('overflow', '    n = usize(u8(n) @+ 253)', 'integer overflow'),
    ('divide', '    n = 1 @/ (n - 3)', 'division by zero'),
    ('std', '    @xs->keep_first(n + 1)', 'keep_first(4) is out of range for a length of 3'),
    ('group', '    @taskgroup (io, limit: n - 3) {\n        n += 1\n    }', 'taskgroup limit must be positive'),
    ('task', '    taskgroup (io) {\n        spawn fail(n)\n    }', 'a task failed'),
]
PROGRAM = '''import std

fn fail(n: usize) {
    if n > 0 {
        panic("a task failed")
    }
}

fn main(IO) {
    var xs = List<u8>.from([1, 2, 3])
    var n: usize = xs.len()
PAD    if n == 3 {
BODY
    }
    n += 1
    xs->push(1)
    fail(n + xs.len())
}
'''


def build(source, out, *more):
    subprocess.run([kova, 'build', '--target=browser-wasm', f'--out-dir={work / out}', *flags, *more, source],
                   check=True, stdout=subprocess.DEVNULL)
    return (work / out / 'app.wasm').read_bytes()


def said(out):
    done = subprocess.run(['node', runner, work / out / 'app.wasm'], capture_output=True, text=True)
    assert done.returncode != 0, done
    return done.stderr.splitlines()[0]


def expect(got, want):
    assert got == want, f'printed {got!r}, not {want!r}'


def place(text, at):
    before = text[:at]
    return f'{before.count(chr(10)) + 1}:{at - (before.rfind(chr(10)) + 1) + 1}'


def program(body, lines):
    text = PROGRAM.replace('PAD', '    // pad\n' * lines).replace('BODY', '\n'.join('    ' + x for x in body.split('\n')))
    text = text.replace('IO', 'io: std::Io' if '(io' in body else '')
    if '(io' not in body:
        text = text.removeprefix('import std\n\n')
    at = text.find('@')
    if at < 0:
        return text, place(text, text.index('panic("a task'))
    return text.replace('@', ''), place(text, at)


source = work / 'caf\u00e9.kova'
for name, body, reason in PANICS:
    text, at = program(body, 0)
    source.write_text(text)
    build(source, 'out')
    expect(said('out'), f'panic: {reason} at caf\u00e9.kova:{at}')

# Numbers of two and three bytes, at both sides of each limit.
for line in (127, 128, 16383, 16384):
    first = program(PANICS[0][1], 0)[1]
    text, at = program(PANICS[0][1], line - int(first.split(':')[0]))
    assert at.startswith(f'{line}:')
    source.write_text(text)
    kept = build(source, 'out')
    expect(said('out'), f'panic: stop at caf\u00e9.kova:{at}')
    # The code of an earlier build, whose lines have moved, doesn't show in this one.
    assert kept == build(source, 'fresh', '--no-cache')
    assert kept == build(source, 'fresh', '--no-cache')
for column in (127, 128, 16383, 16384):
    # The index's bracket stands after a string, on a line of its own as the formatter has it.
    text, _ = program(f'    n += 20_000\n    let b: u8 = (\n        "{"x" * (column - 23)}".bytes()[n]\n    )\n    n = usize(b)', 0)
    source.write_text(text)
    build(source, 'out')
    row, line = next((i, x) for i, x in enumerate(text.splitlines(), 1) if '.bytes()[n]' in x)
    assert line.index('[') + 1 == column, line.index('[')
    expect(said('out'), f'panic: index 20003 is out of range for a length of {column - 23} at '
                        f'caf\u00e9.kova:{row}:{line.index("[") + 1}')

# The checking heap prints the place that a block was allocated at.
heap = work / 'heap.kova'
heap.write_text('''import std::ptr

fn main() {
    var xs: List<u64> = List<u64>.new()
    xs->push(1)
    let p: Ptr<u64> = ptr::of(mut xs[0])
    xs->reserve(100)
    ptr::write(p, 7)
}
''')
plain = build(heap, 'heap')
build(heap, 'heap', '--internal-checked-heap')
expect(said('heap'), 'heap check: write to freed memory (a block of 32 bytes allocated at heap.kova:5:5)')
assert plain == build(heap, 'heap')
