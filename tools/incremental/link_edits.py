"""Exercise relocations between changed immediates and across changes of the live graph."""
import os
import random
import re
import subprocess


def pointer_tables(text):
    # The interface keeps a function pointer live even when the string table disappears.
    witness = '''const BASE: [2]String = ["alpha", "bravo"]

interface Value {
    fn (x: Self).get() u8
}

struct Number implements Value {
    n: u8,
}

fn (x: Number).get() u8 {
    return x.n
}

fn read(x: Value) u8 {
    return x.get()
}
'''
    # Three witness pointers and two base strings make 59 and 60 words hit 64 and 65 slots.
    for count, route in ((2, 'new'), (3, 'kept'), (1, 'kept'), (0, 'kept'), (4, 'kept'),
                         (59, 'kept'), (60, 'new'), (59, 'new'), (2, 'kept')):
        table = ''
        lookup = 'return BASE[usize(n % 2)][0]'
        if count:
            words = ', '.join(['"alpha"'] * count)
            if count > 4:
                words = '\n' + '    "alpha",\n' * count
            table = f'\nconst WORDS: [{count}]String = [{words}]\n'
            lookup = f'return WORDS[usize(n % {count})][0] + BASE[usize(n % 2)][0]'
        source = text.replace('import c', 'import c\n\n' + (witness + table).rstrip()).replace(
            'return c::first() + 1', 'let n: u8 = read(Number{ n: c::first() })\n    ' + lookup)
        yield source, 195 if count else 98, route + ' C shell'
        if not count:
            # Growing the generated display code moves the method adapter, not its table.
            yield source.replace('n: u8,', 'n: u8,\n    extra: u8 = 0,').replace(
                'first() }', 'first(), .. }'), 98, 'kept C shell'


def sources(rng, count):
    # Keep both imports reachable from main even when a caller drops its last use of one.
    main = """import demo::calls
import demo::left
import demo::right
import std

fn main(io: std::Io) u8 {
    if count(io) == 0 {
        return 0
    }
    return calls::run(left::step_0(right::step_0(7)))
}
"""
    # Cross the default code reuse threshold without a test-only environment switch.
    files = {'main.kova': main + '// ' + 'a' * 70000 + '\n'}
    for side in ('left', 'right'):
        files[f'{side}/steps.kova'] = '\n'.join(
            f'pub fn step_{i}(x: u8) u8 {{\n    return (x ^ {rng.randrange(1, 127)}) +% {i + 1}\n}}\n'
            for i in range(2 if side == 'left' else 0, 32))
    files['calls/apply.kova'] = 'pub fn apply(x: u8, f: fn(u8) u8) u8 {\n    return f(x)\n}\n'
    # Identical bodies with distinct check sites, both reached on the first move.
    def step(i, add):
        return f'pub fn step_{i}(x: u8) u8 {{\n    return (x & 15) + {add}\n}}\n'

    pair = [step(0, 1), step(1, 1)]
    files['left/pair.kova'] = '// move\n' * 11 + '\n'.join(pair)
    before, after = 23, 57
    calls = [('left', 1, False), ('right', 1, True)]
    bias = 12
    for j in range(count):
        if j == 1:
            # One changed byte on each side of a bound call. Neither new byte owns its displacement.
            before, after = 41, 69
        elif j in (2, 4):
            # Make a definition live, then change the live set again. Each
            # relink is followed by a body-only edit against that result.
            calls.append(('left', j, j == 4))
        elif j in (3, 5):
            before, after = rng.sample(range(11, 99), 2)
        elif j in (6, 7):
            # Relink once, then swap two direct calls without changing the
            # instruction lengths or live set. The saved fixup targets differ.
            before, after = 41, 52
            calls = [('left', 1, False), ('right', 1, True), ('left', 2, False)]
            calls.extend(('left', i, False) for i in ((1, 2) if j == 6 else (2, 1)))
        elif j and j % 8 in (0, 1):
            calls = [('left', 1, False), ('right', 1, True)]
            if j % 8:
                calls.reverse()
            before, after = rng.sample(range(11, 99), 2)
        elif j > 1:
            action = rng.randrange(7)
            if action == 0 and len(calls) > 1:
                calls.pop(rng.randrange(len(calls)))
            elif action < 4:
                target = rng.choice(('left', 'right')), rng.randrange(8), rng.choice((True, False))
                if action == 1 and len(calls) < 8:
                    calls.insert(rng.randrange(len(calls) + 1), target)
                else:
                    calls[rng.randrange(len(calls))] = target
            elif action == 4:
                bias = rng.randrange(11, 99)
            else:
                before, after = rng.sample(range(11, 99), 2)
        lines = [f'import demo::{side}' for side in sorted({side for side, _, _ in calls})]
        lines += ['', f'const BIAS: u8 = {bias}', '', 'pub fn run(x: u8) u8 {', f'    var y: u8 = (x ^ BIAS) +% {before}']
        for side, i, indirect in calls:
            name = f'{side}::step_{i}'
            lines.append(f'    y = apply(y, {name})' if indirect else f'    y = {name}(y)')
        lines += [f'    return y ^ {after}', '}', '']
        files['calls/run.kova'] = '\n'.join(lines)
        # The caller can silence a warning in another file. Move that parameter independently.
        call = ('return workers(io)', 'let f: fn(std::Io) usize = workers\n    return f(io)',
                'return 1')[j // 3 % 3]
        files['count.kova'] = f'import std\n\nfn count(io: std::Io) usize {{\n    {call}\n}}\n'
        files['workers.kova'] = ('import std\n\n' + '// move\n' * (j // 5 % 3)
                                 + 'fn workers(io: std::Io) usize {\n    let cpu = io.cpu()\n    return cpu.parallelism()\n}\n')
        # Rename the parameter of a retained C entry, then drop the entry altogether.
        param = ('', 'item', 'value', '')[j // 8 % 4]
        files['entry.kova'] = (f'import std::ptr\n\nexport c fn read_entry({param}: Ptr<u8>) u8 {{\n'
                               f'    return ptr::read({param})\n}}\n' if param else '// No export.\n')
        yield files.copy()
        if j % 32 == 7:
            # Undo repeated moves without changing calls, then swap the declarations, move
            # one to another file and change its body as it comes back.
            # Move across a power of ten first at the brace, then at a checked addition.
            for n in (12, 13, 14, 13, 12, 996, 997, 998, 997, 996):
                files['left/pair.kova'] = '// move\n' * n + '\n'.join(pair)
                yield files.copy()
            files['left/pair.kova'] = '// move\n' * 12 + '\n'.join(reversed(pair))
            yield files.copy()
            files['left/other.kova'] = pair[0]
            files['left/pair.kova'] = pair[1]
            yield files.copy()
            pair[0] = step(0, rng.randrange(2, 16))
            files['left/other.kova'] = '// Empty.\n'
            files['left/pair.kova'] = '// move\n' * 11 + '\n'.join(pair)
            yield files.copy()


def growing():
    # Two edited files leave a small index. The addition introduces another reference to the
    # same panic routine, grows the first body and moves all the following source locations.
    files = {
        'main.kova': 'import demo::part\n\nfn main() u8 {\n    return digit(part::step_0(delta(u8(1), u8(1))))\n}\n',
        'later.kova': 'fn later<T>(a: T, b: T) u8 {\n    return delta(a, b)\n}\n',
        'generic.kova': 'fn delta<T>(_: T, _: T) u8 {\n    return 1\n}\n',
    }
    for part in range(8):
        files[f'part/steps{part}.kova'] = '// ' + 'a' * 8500 + '\n\n' + '\n'.join(
            ('pub ' if i == 0 else '') + f'fn step_{i}(a: u8) u8 {{\n    var v: u8 = a + 1\n    v += 1\n'
            + ('    return v & 15\n' if i == 95 else f'    return step_{i + 1}(v & 15)\n') + '}\n'
            for i in range(12 * part, 12 * (part + 1)))
    original = files['part/steps4.kova']
    for digit, lines in [(1, 0), (2, 0), (2, 1), (3, 1), (4, 2), (5, 2), (5, 0)]:
        files['digit.kova'] = f'fn digit(a: u8) u8 {{\n    return a + {digit}\n}}\n'
        files['part/steps4.kova'] = original.replace('    v += 1\n', '    v += 1\n' * (lines + 1), 1)
        yield files.copy()
        if digit == 3:
            # A new call asks for an omitted template and a different instance of its callee.
            # Edit that callee with both instances live, then drop the call on the next step.
            files['digit.kova'] = files['digit.kova'].replace('a + 3', 'a + later(u16(1), u16(2))')
            yield files.copy()
            # Change definitions inherited by the new index, not just the ones it wrote.
            files['part/steps2.kova'] = files['part/steps2.kova'].replace('a + 1', 'a + 3', 1)
            yield files.copy()
            files['generic.kova'] = files['generic.kova'].replace('return 1', 'return 4')
            yield files.copy()


def moving():
    # Moving these leaves changes their positions but not their code. The next index must keep
    # the new positions even when the next edit leaves those bodies alone.
    def part(i, added, first='a +% 1'):
        return '\n'.join(
            f'fn leaf_{k}(a: u8) u8 {{\n    return {first if k == 12 * i + 6 else "a +% 1"}\n}}\n\n'
            + ('pub ' if k == 0 else '') + f'fn step_{k}(a: u8) u8 {{\n    let b: u8 = leaf_{k}(a)\n'
            + ('    return b\n' if k == 95 else f'    return step_{k + 1}(b) +% {added}\n') + '}\n'
            for k in range(12 * i, 12 * i + 12)) + ('\nfn extra(a: u8) u8 {\n    return a +% 5\n}\n' if 'extra' in first else '')
    pad = '// ' + 'a' * 8500 + '\n\n'
    files = {'main.kova': 'import demo::part\n\nfn main() u8 {\n    return part::step_0(1)\n}\n'}
    down = ['', '// one\n\n', '// one\n// two\n\n']
    for i in range(8):
        files[f'part/steps{i}.kova'] = pad + part(i, 1)
    yield files.copy()
    moved = 'part/steps4.kova'
    for n, (lines, first) in enumerate([
            (1, 'a +% 1'), (1, 'a +% 1'), (2, 'a +% 1'), (2, 'a +% 1'),  # down, down again, and an index after each
            (2, 'a +% 7'), (2, 'extra(a)'), (2, 'extra(a)'), (2, 'extra(a)'),  # a name that the whole file hasn't
            (2, 'a +% true'), (2, 'a + 9'), (0, 'a + 9'), (0, 'a +% 1')]):
        files[moved] = pad + down[lines] + part(4, 1, first=first)
        # Enough of two more files that each step leaves an index.
        for other in (1, 2):
            files[f'part/steps{other}.kova'] = pad + part(other, n + 2)
        yield files.copy()


def operators():
    # Renaming the type changes the inlined operator's name but not its caller's code. Later
    # edits must preserve that dependency so changing the operator rebuilds the caller.
    def part(i, added):
        return '// ' + 'a' * 8500 + '\n\n' + '\n'.join(
            f'{"pub " if k % 12 == 0 else ""}fn step_{k}(a: u8) u8 {{\n'
            + (f'    return a +% {added}\n' if k == 95 else f'    return step_{k + 1}(a) +% {added}\n') + '}\n'
            for k in range(12 * i, 12 * i + 12))
    files = {f'part/steps{i}.kova': part(i, 1) for i in range(8)}
    for n, (name, more) in enumerate([('One', 1), ('Two', 1), ('Two', 1), ('Two', 1), ('Two', 2), ('Two', 2), ('Two', 3), ('One', 3), ('One', 4)]):
        files['main.kova'] = ('import demo::part\n\nfn main() u8 {\n    return twice(part::step_0(1))\n}\n\n'
                              f'fn twice(n: u8) u8 {{\n    let a = {name}{{ n: n }}\n    return (a + a).n\n}}\n')
        files['sums.kova'] = (f'struct {name} {{\n    n: u8,\n}}\n\nfn (a: {name}) + (b: {name}) {name} {{\n'
                              f'    return {name}{{ n: a.n +% b.n +% {more} }}\n}}\n')
        for i in (1, 2):
            files[f'part/steps{i}.kova'] = part(i, n + 1)
        yield files.copy()


def outgrowing():
    # A direct link writes a small index even if most of the code isn't the whole file's. The next one that leaves an
    # index writes a whole file again. Neither may show in the product, nor in the edits after it.
    def part(i, added):
        return '// ' + 'a' * 8500 + '\n\n' + '\n'.join(
            f'{"pub " if k % 12 == 0 else ""}fn step_{k}(a: u8) u8 {{\n    var v: u8 = a\n'
            + f'    for i in 0..<u8({added}) {{\n        v = v *% 3 +% i\n    }}\n'
            + ('    return v\n' if k == 95 else f'    return step_{k + 1}(v)\n') + '}\n'
            for k in range(12 * i, 12 * i + 12))
    files = {'main.kova': 'import demo::part\n\nfn main() u8 {\n    return part::step_0(1)\n}\n'}
    files |= {f'part/steps{i}.kova': part(i, 9) for i in range(8)}
    yield files.copy()
    for n in range(8):
        # Another two files each time, with another size of code.
        for i in (n % 8, (n + 1) % 8):
            files[f'part/steps{i}.kova'] = part(i, 9).replace('return step_', f'return {n + 1} +% step_')
        yield files.copy()


def chain(root, compiler, seed, count):
    compare(root, compiler, seed, sources(random.Random(seed), count))


def compare(root, compiler, seed, edits, writes=False, outgrows=False):
    """`writes`: each step that builds must leave a new index, or the next one does the same work again.
    `outgrows`: a later step must write a whole one."""
    cache = root / 'cache'
    env = dict(HOME=str(root), PATH='/usr/bin:/bin', XDG_CACHE_HOME=str(cache), KOVA_INTERNAL_REUSE_REPORT='1')
    (root / 'kova.toml').write_text('name = "demo"\nversion = "0.1.0"\n')
    product = root / 'kova-out/dev/demo'
    previous = {}
    kept, whole = None, set()
    for j, files in enumerate(edits):
        for name, text in files.items():
            if text != previous.get(name):
                path = root / 'src' / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
                os.utime(path, (1500000000, 1500000000))
        previous = files
        wrong = any('+% true' in text for text in files.values())
        images, said = [], []
        for flags in ([], ['--no-cache']):
            result = subprocess.run([compiler, 'build', *flags, '.'], cwd=root, env=env, capture_output=True)
            assert (result.returncode != 0) == wrong, (seed, j, result.stderr)
            assert b'reuse: fault:' not in result.stderr, (seed, j, result.stderr)
            errors = re.sub(rb'^reuse: .*\n', b'', result.stderr, flags=re.M)
            said.append((result.returncode, result.stdout, errors))
            if not wrong:
                images.append(product.read_bytes())
            if writes and not flags and not wrong:
                before, kept = kept, {(p.name, p.stat().st_ino, p.stat().st_mtime_ns) for p in cache.glob('**/programs/**/*') if p.is_file()}
                # A small one's name has the whole one's digest in it.
                whole |= {name for name, *_ in kept if re.fullmatch(r'(?:[0-9a-f]{16}-){2}[0-9a-f]{16}', name)}
                assert kept and not (before and kept <= before), (seed, j, 'no new index')
            if not j and not flags:
                # A disabled cache or development-only install would compare two ordinary links.
                assert any(images[0] in p.read_bytes() for p in cache.rglob('*') if p.is_file()), 'no saved executable'
        assert wrong or images[0] == images[1], (seed, j, files.get('calls/run.kova'))
        assert said[0] == said[1], (seed, j, said)
    assert not outgrows or len(whole) > 1, (seed, 'no second whole index')


def switch_and_merge(root, compiler):
    src = root / 'src'
    src.mkdir(parents=True)
    (root / 'kova.toml').write_text('name = "demo"\nversion = "0.1.0"\n')
    (src / 'main.kova').write_text('fn main() u8 {\n    return step_0() +% feature()\n}\n\n// ' + 'a' * 70000 + '\n')
    (src / 'main.test.kova').write_text('import std::testing\n\ntest "combined" {\n    testing::expect(main() != 0)\n}\n')
    product = root / 'kova-out/dev/demo'

    def run(command, clean):
        env = dict(HOME=str(root), PATH='/usr/bin:/bin')
        if clean:
            env['XDG_CACHE_HOME'] = str(root / 'fresh' / stage / command)
        elif stage == 'merge' and command == 'build':
            # Keep the same invocation key across the switch: the report is part of it.
            env['KOVA_INTERNAL_REUSE_REPORT'] = '1'
        result = subprocess.run([compiler, command, '.'], cwd=root, env=env, capture_output=True)
        assert not result.returncode, (stage, command, result.stderr)
        if 'KOVA_INTERNAL_REUSE_REPORT' in env:
            assert re.findall(rb'reuse: (\d+) bodies checked', result.stderr) == [b'1'], result.stderr
        errors = re.sub(rb'^reuse: .*\n', b'', result.stderr, flags=re.M)
        output = result.stdout
        if command == 'test':
            output = output.replace(b'cached  ', b'pass  ').replace(b', 1 cached', b'')
        return output, errors, product.read_bytes() if command == 'build' else None

    for stage, step, feature in [('base', 1, 1), ('feature', 1, 2), ('switch', 2, 1),
                                 ('back', 1, 2), ('merge', 2, 2), ('undo', 1, 2)]:
        (src / 'feature.kova').write_text(f'fn feature() u8 {{\n    return {feature}\n}}\n')
        for part in range(2):
            (src / f'steps{part}.kova').write_text('\n'.join(
                f'fn step_{i}() u8 {{\n    return ' + (f'step_{i + 1}() +% ' if i < 39 else '') + f'{step}\n}}\n'
                for i in range(part * 20, part * 20 + 20)))
        for command in ('build', 'check', 'test'):
            assert run(command, False) == run(command, True), (stage, command)


def line_fields(root, compiler):
    # A comment moves the call and panic but not the literal that looks like a site: its function is made again.
    src = root / 'src'
    src.mkdir(parents=True)
    (root / 'kova.toml').write_text('name = "demo"\nversion = "0.1.0"\n')
    (src / 'main.kova').write_text('fn main() {\n    call()\n}\n\n// ' + 'a' * 70000 + '\n')
    env = dict(HOME=str(root), PATH='/usr/bin:/bin', KOVA_INTERNAL_REUSE_REPORT='1')
    product = root / 'kova-out/dev/demo'
    for n in (12, 13, 7, 8, 7, 9, 97, 98, 97, 100, 101, 997, 998, 997, 1001, 1002, 12):
        (src / 'calls.kova').write_text('// move\n' * n + '''fn call() {
    fail(1)
}

fn fail(n: u8) {
    if n == 1 {
        panic("src/calls.kova:19:9")
    }
}
''')
        outputs = []
        for flags in ([], ['--no-cache']):
            build = subprocess.run([compiler, 'build', *flags, '.'], cwd=root, env=env, capture_output=True)
            assert not build.returncode and b'reuse: fault:' not in build.stderr, build.stderr
            if n == 13 and not flags:
                assert re.findall(rb'reuse: (\d+) bodies checked', build.stderr) == [b'1'], build.stderr
                run = subprocess.run([product], cwd=root, env=env, capture_output=True)
                assert run.returncode and b'src/calls.kova:20:' in run.stderr, run.stderr
                assert b'src/calls.kova:19:9' in run.stderr, run.stderr
            outputs.append(product.read_bytes())
        assert outputs[0] == outputs[1], n


# Every way for a source line to get into a program or a test's report. Each is in a function of its own.
POSITIONS = {
    'src/positions.kova': """import std

enum Failure implements std::Error {
    Bad,
}

struct Wrapped implements std::Error {
    cause: Failure,
}

struct Guard implements std::Cleanup {
    n: u8,
}

fn (g: mut Guard)->cleanup() {
    debug_print(g.n)
}

fn value(n: u8) {
    debug_print(n)
}

fn plain() {
    debug_print("plain")
}

fn empty() {
    debug_print("")
}

fn pieces(n: u8) {
    debug_print("${n} and ${n + 1}")
}

fn cleaned() {
    let g: Guard = Guard{ n: 1 }
    debug_print(g.n + 1)
}

fn call(f: fn() u8) u8 {
    return f()
}

fn closed(n: u8) u8 {
    return call(fn() u8 {
        debug_print(n)
        return n + 1
    })
}

fn instance<T>(a: T, _: T) {
    debug_print(a)
}

iterator numbers(n: u8) u8 {
    debug_print("turn ${n}")
    yield n + 1
}

fn turns(n: u8) {
    for x in numbers(n) {
        debug_print(x)
    }
}

fn locked(m: std::Mutex<u8>) {
    lock mut m {
        m.* += 1
        debug_print(m)
    }
}

fn worker(n: u8) !Failure {
    debug_print(n)
    if n != 0 {
        return Failure.Bad
    }
}

fn grouped(n: u8, io: std::Io) !Failure {
    taskgroup (io, limit: 1) {
        try spawn worker(n)
    }
}

fn traced(n: u8) !Failure {
    try worker(n)
}

fn wrapped(n: u8) !Wrapped {
    let r: !Failure = traced(n)
    if r.error != null {
        return Wrapped{ cause: r.error }
    }
}

fn stopped(n: u8) {
    if n != 0 {
        panic("stopped")
    }
}

fn stopped_with(n: u8) {
    if n != 0 {
        panic("stopped with ${n}")
    }
}

fn indexed(xs: []u8, n: usize) u8 {
    return xs[n]
}

fn sliced(xs: []u8, n: usize) usize {
    return xs[n..].len()
}

fn added(n: u8) u8 {
    return n + 1
}

fn divided(n: u8) u8 {
    return 100 / n
}

fn shifted(n: u32) u32 {
    return 1 << n
}

fn converted(n: u32) u8 {
    return u8(n)
}

fn every(n: u8, io: std::Io) {
    value(n)
    plain()
    empty()
    pieces(n)
    cleaned()
    debug_print(closed(n))
    instance(n, n)
    instance("text", "text")
    turns(n)
    locked(std::Mutex<u8>.new(n))
    debug_print(grouped(n, io).error != null)
    debug_print(wrapped(n).error != null)
    stopped(n - n)
    stopped_with(n - n)
    let xs: [3]u8 = [1, 2, 3]
    debug_print(indexed(xs, usize(n)))
    debug_print(sliced(xs, usize(n)))
    debug_print(added(n))
    debug_print(divided(n))
    debug_print(shifted(u32(n)))
    debug_print(converted(u32(n)))
}
""",
    'src/positions.test.kova': """import std::testing

test "debug lines" (sim: testing::World) {
    every(1, sim.io())
}

test "expect" {
    testing::expect(false)
}

test "expect equal" {
    testing::expect(added(1) == 3)
}

test "expect near" {
    testing::expect_near(1.0, 2.0, 0.5)
}

test "expect wire" {
    testing::expect_wire(u32(1), "2")
}

test "trace" {
    try wrapped(1)
}

test "group trace" (sim: testing::World) {
    try grouped(1, sim.io())
}

test "stopped" {
    stopped(1)
}

test "stopped with" {
    stopped_with(1)
}

test "indexed" {
    debug_print(indexed([1, 2], 2))
}

test "sliced" {
    debug_print(sliced([1, 2], 3))
}

test "added" {
    debug_print(added(255))
}

test "divided" {
    debug_print(divided(0))
}

test "shifted" {
    debug_print(shifted(32))
}

test "converted" {
    debug_print(converted(256))
}
""",
}

# The same of a function that C calls, and of what the program gives C.
C_POSITIONS = {
    'src/calls.kova': """import c

struct Count {
    n: i32,
}

c fn read(count: Count) i32 {
    debug_print(count.n)
    return count.n + 1
}

export c fn demo_first(n: u8) u8 {
    debug_print(n)
    return 100 / n
}

#c(blocks)
fn called() i32 {
    let count: Count = Count{ n: 1 }
    let n: i32 = c::visit(read, count)
    debug_print(n)
    return n
}
""",
}


def positions(root, compiler, with_c):
    (root / 'src').mkdir(parents=True)
    texts = POSITIONS
    if with_c:
        texts = {**POSITIONS, **C_POSITIONS}
        (root / 'c.h').write_text('#include <stdint.h>\nstatic inline int32_t visit(int32_t (*f)(void *), void *ctx) { return f(ctx); }\n')
    (root / 'kova.toml').write_text('name = "demo"\nversion = "0.1.0"\n')
    (root / 'src/main.kova').write_text('import std\n\nfn main(io: std::Io) {\n    every(1, io)\n' + '    debug_print(called())\n' * with_c + '}\n\n// ' + 'a' * 70000 + '\n')
    env = dict(HOME=str(root), PATH='/usr/bin:/bin', KOVA_INTERNAL_REUSE_REPORT='1')
    product = root / 'kova-out/dev/demo'
    # One line with all numbers as wide as before, then widths that change, then back.
    for n in (200, 201, 203, 0, 1, 201):
        for name, text in texts.items():
            (root / name).write_text('// move\n' * n + text)
        for command in ('build', 'test'):
            ends = []
            for flags in ([], ['--no-cache']):
                ran = subprocess.run([compiler, command, *flags, '.'], cwd=root, env=env, capture_output=True)
                assert ran.returncode == (command == 'test') and b'reuse: fault:' not in ran.stderr, (n, command, ran.stdout, ran.stderr)
                end = [re.sub(rb'^reuse: .*\n', b'', ran.stderr, flags=re.M),
                       re.sub(rb', \d+ cached| --seed=\d+', b'', ran.stdout.replace(b'cached  ', b'pass  '))]
                if command == 'build':
                    run = subprocess.run([product], cwd=root, env=env, capture_output=True)
                    assert not run.returncode, run.stderr
                    end += [run.stdout, run.stderr, product.read_bytes()]
                ends.append(end)
            assert ends[0] == ends[1], (n, command, ends[0][:4], ends[1][:4])


def smoke(root, compiler):
    root.mkdir()
    line_fields(root / "lines", compiler)
    positions(root / 'positions', compiler, False)
    positions(root / 'c-positions', compiler, True)
    chain(root, compiler, seed=5012, count=32)
    (root / 'growth').mkdir()
    compare(root / 'growth', compiler, 'growth', growing())
    (root / 'moving').mkdir()
    compare(root / 'moving', compiler, 'moving', moving(), writes=True)
    (root / 'operators').mkdir()
    compare(root / 'operators', compiler, 'operators', operators(), writes=True)
    (root / 'outgrowing').mkdir()
    compare(root / 'outgrowing', compiler, 'outgrowing', outgrowing(), writes=True, outgrows=True)
    switch_and_merge(root / 'branches', compiler)
