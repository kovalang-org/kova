#!/usr/bin/env python3
"""Replay checked packets after signature edits, including rejected callers."""
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

from holes import TOML


# Bodies skipped and fragments reused in the build after the edit. A rejected edit reuses nothing.
HITS = {'retyped': (1, 1), 'bound': (1, 1), 'instance-slots': (0, 2), 'swapped': (1, 2)}


def edits():
    # Keep the caller and a control body in a stationary file. The control
    # must survive even when the changed declaration has a different length.
    main = 'fn main() u8 {\n    return stable() + score(3)\n}\n'
    score = 'fn score(n: u8) u8 {\n    return n\n}\n'
    extra = 'fn score(n: u8, delta: u8) u8 {\n    return n + delta\n}\n'
    yield 'added', main, score, extra
    yield 'removed', main.replace('score(3)', 'score(3, 1)'), extra, score
    yield 'retyped', main, score, score.replace('n: u8', 'n: u16').replace('return n', 'return u8(n)')
    yield 'result', main, score, score.replace(') u8', ') u16').replace('return n', 'return u16(n)')
    generic = 'import std\n\nfn score<T: std::Clone>(n: T) u8 {\n    return 3\n}\n'
    yield 'bound', main.replace('score(3)', 'score(u8(3))'), generic, generic.replace('Clone', 'Clone & std::AnyThread')
    receiver = ('struct Crate {\n    n: u8,\n}\n\nstruct Bag {\n    n: u8,\n}\n\n'
                'fn (b: Crate).score() u8 {\n    return b.n\n}\n')
    yield 'receiver', main.replace('score(3)', 'Crate{ n: 3 }.score()'), receiver, receiver.replace('b: Crate', 'b: Bag')
    # An unchanged body can construct a type first interned by a signature
    # it never names. Swap discovery order without moving the generic.
    wrap = ('struct Wrap<T> {\n    n: T,\n}\n\n'
            'fn left(x: Wrap<u8>) u8 {\n    return u8(x.n)\n}\n\n'
            'fn right(x: Wrap<u16>) u8 {\n    return u8(x.n)\n}\n')
    swapped = wrap.replace('left(x: Wrap<u8>', 'left(x: Wrap<u16>').replace('right(x: Wrap<u16>', 'right(x: Wrap<u8>')
    caller = 'fn main() u8 {\n    let w = Wrap<u8>{ n: 5 }\n    return stable() + w.n\n}\n'
    yield 'instance-slots', caller, wrap, swapped
    # Public aliases expose another module's type under a local name.
    alias = 'pub type Amount = u8\n'
    caller = 'import shop::api\n\nfn main() u8 {\n    let n: api::Amount = 3\n    return stable() + n\n}\n'
    yield 'public-alias', caller, alias, alias.replace('u8', 'u16')
    # Same ordinal count, same semantic candidate, different raw slot.
    other = score.replace('score', 'other').replace('return n', 'return 9')
    yield 'swapped', main, score + '\n' + other, other + '\n' + score


def exercise(compiler, root, name, caller, before, after):
    package = root / 'pkg'
    source = package / 'src'
    source.mkdir(parents=True)
    (package / 'kova.toml').write_text(TOML.format('shop'))
    (source / 'main.kova').write_text(caller + '\nfn stable() u8 {\n    return 1\n}\n')
    decl = source / ('api/api.kova' if name == 'public-alias' else 'data.kova')
    decl.parent.mkdir(exist_ok=True)

    def build(text, cache='1', verify='0'):
        decl.write_text(text)
        env = dict(os.environ, XDG_CACHE_HOME=str(root / 'cache'), KOVA_CACHE=cache,
                   KOVA_CACHE_VERIFY=verify, KOVA_INTERNAL_CACHE_STATS='1')
        p = subprocess.run([compiler, 'build', '.'], cwd=package, env=env, capture_output=True)
        stats = re.search(rb'check summaries: .*?skipped (\d+)', p.stderr)
        early = re.search(rb'native fragments: .*?early (\d+)', p.stderr)
        stderr = re.sub(rb'^(check summaries|native fragments):.*\n', b'', p.stderr, flags=re.M)
        product = (package / 'kova-out/dev/shop').read_bytes() if not p.returncode else None
        return (p.returncode, p.stdout, stderr, product), tuple(int(m[1]) if m else 0 for m in (stats, early))

    prime, _ = build(before)
    assert prime[0] == 0, (name, prime[:3])
    warm, hits = build(after)
    fresh, _ = build(after, cache='0')
    verified, _ = build(after, verify='1')
    assert warm == fresh == verified, (name, warm[:3], fresh[:3], verified[:3])
    assert warm[0] == int(name in ('added', 'removed', 'result', 'receiver', 'public-alias')), (name, warm[:3])
    # Without these hits the comparison above is between two fresh builds.
    assert hits == HITS.get(name, (0, 0)), (name, hits)


if __name__ == '__main__':
    for edit in edits():
        with tempfile.TemporaryDirectory() as tmp:
            exercise(Path(sys.argv[1]).resolve(), Path(tmp), *edit)
        print(edit[0], 'passed')
    print(f'signature pairs: {len(list(edits()))} passed')
