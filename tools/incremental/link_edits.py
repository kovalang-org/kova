"""Exercise relocations between changed immediates and across changes of the live graph."""
import os
import random
import re
import subprocess


def sources(rng, count):
    # Keep both imports reachable from main even when a caller drops its last use of one.
    main = 'import demo::calls\nimport demo::left\nimport demo::right\n\nfn main() u8 {\n    return calls::run(left::step_0(right::step_0(7)))\n}\n'
    # Cross the default code reuse threshold without a test-only environment switch.
    files = {'main.kova': main + '// ' + 'a' * 70000 + '\n'}
    for side in ('left', 'right'):
        files[f'{side}/steps.kova'] = '\n'.join(
            f'pub fn step_{i}(x: u8) u8 {{\n    return (x ^ {rng.randrange(1, 127)}) +% {i + 1}\n}}\n'
            for i in range(32))
    files['calls/apply.kova'] = 'pub fn apply(x: u8, f: fn(u8) u8) u8 {\n    return f(x)\n}\n'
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
        yield files.copy()


def growing():
    # Two edited files leave a small index. The addition introduces another reference to the
    # same panic routine, grows the first body and moves all the following source locations.
    files = {
        'main.kova': 'import demo::part\n\nfn main() u8 {\n    return digit(part::step_0(delta(u8(1), u8(1))))\n}\n',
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
            # Change definitions inherited by the new index, not just the ones it wrote.
            files['part/steps2.kova'] = files['part/steps2.kova'].replace('a + 1', 'a + 3', 1)
            yield files.copy()
            files['generic.kova'] = files['generic.kova'].replace('return 1', 'return 4')
            yield files.copy()


def chain(root, compiler, seed, count):
    compare(root, compiler, seed, sources(random.Random(seed), count))


def compare(root, compiler, seed, edits):
    cache = root / 'cache'
    env = dict(HOME=str(root), PATH='/usr/bin:/bin', XDG_CACHE_HOME=str(cache))
    (root / 'kova.toml').write_text('name = "demo"\nversion = "0.1.0"\n')
    product = root / 'kova-out/dev/demo'
    previous = {}
    for j, files in enumerate(edits):
        for name, text in files.items():
            if text != previous.get(name):
                path = root / 'src' / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text(text)
                os.utime(path, (1500000000, 1500000000))
        previous = files
        images = []
        for flags in ([], ['--no-cache']):
            result = subprocess.run([compiler, 'build', *flags, '.'], cwd=root, env=env, capture_output=True)
            assert not result.returncode, (seed, j, result.stderr)
            images.append(product.read_bytes())
            if not j and not flags:
                # A disabled cache or development-only install would compare two ordinary links.
                assert any(images[0] in p.read_bytes() for p in cache.rglob('*') if p.is_file()), 'no saved executable'
        assert images[0] == images[1], (seed, j, files.get('calls/run.kova'))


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


def smoke(root, compiler):
    root.mkdir()
    chain(root, compiler, seed=5012, count=32)
    (root / 'growth').mkdir()
    compare(root / 'growth', compiler, 'growth', growing())
    switch_and_merge(root / 'branches', compiler)
