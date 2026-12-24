"""Writes `deep.kova`, whose `run` nests one form N deep, and a test of it, into a directory."""

import pathlib
import sys

form, n, out = sys.argv[1], int(sys.argv[2]), pathlib.Path(sys.argv[3])
inc = 'fn inc(x: i32) i32 {\n    return x + 1\n}\n\n'
head = ''
if form == 'calls':
    # inc(inc(…(x)…)): the block, N calls and `x`.
    head = inc
    body = 'pub fn run(x: i32) i32 {\n    return ' + 'inc(' * n + 'x' + ')' * n + '\n}\n'
elif form == 'sums':
    # (x + (x + (… + 1))): the block, N parentheses and the operands inside the last.
    body = 'pub fn run(x: i32) i32 {\n    return ' + '(x + ' * n + '1' + ')' * n + '\n}\n'
elif form == 'ifs':
    # Each `if` takes two levels, its statement and its block.
    body = 'pub fn run(x: i32) i32 {\n    var y = x\n' + 'if y < 1000000 {\n' * n + 'y = y + 1\n' + '}\n' * n + '    return y\n}\n'
elif form == 'loops':
    body = 'pub fn run(x: i32) i32 {\n    var y = x\n' + 'for _ in 0..<1 {\n' * n + 'y = y + 1\n' + '}\n' * n + '    return y\n}\n'
elif form == 'types':
    # A local's type and the call that makes its value, N + 1 types deep.
    t = 'List<' * n + 'i32' + '>' * n
    body = 'pub fn run(x: i32) i32 {\n    let xs: ' + t + ' = ' + t + '.new()\n    return x + i32(xs.len()) + 1\n}\n'
elif form == 'chain':
    # A run of N calls on one value, which nests as a tree but not as written.
    head += 'struct B {\n    n: i32,\n}\n\nfn (b: B).add(k: i32) B {\n    return B{ n: b.n + k }\n}\n\n'
    body = 'pub fn run(x: i32) i32 {\n    return B{ n: x }' + '.add(0)' * n + '.add(1).n\n}\n'
elif form == 'defers':
    # Go's `defer`, each before the next: a habit, each statement read inside the one before.
    body = 'pub fn run(x: i32) i32 {\n    var y = x\n    ' + 'defer ' * n + 'y = y + 1\n    return y\n}\n'
elif form == 'iflets':
    # Rust's `if let`, each in the `else` of the one before.
    body = 'pub fn run(x: i32) i32 {\n    ' + 'if let 1 = x {} else ' * n + '{}\n    return x\n}\n'
elif form == 'leaves':
    # Kotlin's `a ?: return`, as `??`: each `return` leaves with the next.
    body = 'pub fn run(x: ?i32) i32 {\n    return x ?? ' + 'return x ?? ' * n + '1\n}\n'
elif form == 'elses':
    # `else` after a value, as Zig's `orelse`: each `return` leaves with the next.
    body = 'pub fn run(x: ?i32) i32 {\n    let y = x else ' + 'return x else ' * n + '1\n    return y\n}\n'
elif form == 'externs':
    # Rust's `extern` declarations, a line each: not nesting, and no limit.
    body = 'extern fn f()\n' * n + 'pub fn run(x: i32) i32 {\n    return x + 1\n}\n'
elif form == 'constants':
    # A constant that takes a default, whose constant is that of the next module, and so on: not nesting either.
    for i in range(n):
        module = out / f'm{i}'
        module.mkdir(parents=True, exist_ok=True)
        uses, value = (f'import deep::m{i + 1}\n\n', f'm{i + 1}::LINK') if i + 1 < n else ('', '1')
        (module / f'm{i}.kova').write_text(f'{uses}pub const LINK: i32 = {value}\n\npub struct Step {{\n    pub n: i32 = LINK,\n}}\n\npub const STEP: Step = Step{{ .. }}\n')
    head = 'import deep::m0\n\n'
    body = 'pub fn run(x: i32) i32 {\n    return x + m0::STEP.n\n}\n'
else:
    sys.exit(f'unknown form {form}')
out.mkdir(parents=True, exist_ok=True)
(out / 'deep.kova').write_text(head + body)
(out / 'deep.test.kova').write_text('import std::testing\n\ntest "run" {\n    testing::expect(run(1) > 1)\n}\n')
