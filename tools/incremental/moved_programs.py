"""Long chains of edits that move declarations between files, each checked from the index that the one before left: its rows
then come from many earlier checks, and each move gives nearly all of them other numbers."""
import random

COUNT, PLACES, TURNS = 12, 14, 40
HELD = {
    'crate': 'struct Crate {\n    n: u32,\n}\n',
    'base': 'const BASE: u32 = 1\n',
    'same': 'type Same = Crate\n',
    'holder': 'struct Holder {\n    all: List<Same>,\n}\n\n#also_mut\nfn (h: Holder).at(i: usize) Same in h {\n    return h.all[i]\n}\n',
}


def edits(seed, nth):
    """The first program, then for each edit its name, its files, what a check must say, and the command that runs it."""
    rng = random.Random(f'moved {seed} {nth}')
    places = {name: i for i, name in enumerate(HELD)} | {i: i for i in range(COUNT)}
    numbers = [0] * COUNT
    for turn in range(TURNS + 1):
        if turn:
            for name in rng.sample(list(places), rng.choice([0, 1, 1, 3])):
                places[name] = rng.randrange(PLACES)
            numbers[rng.randrange(COUNT)] += 1
        broken, spare, more = turn % 11 == 8, turn % 9 == 5, turn % 7 < 4
        out = {}
        for name, place in places.items():
            if name in HELD:
                text = HELD[name]
            else:
                # `main` leads to the first and the test to the second: elsewhere an error is only a warning.
                n = 'true' if broken and name == turn // 11 % 2 else str(numbers[name])
                text = f'/// Gives {numbers[name]} more.\npub fn value_{name}() u32 {{\n    let b = Crate{{ n: BASE }}\n    return b.n + {n}\n}}\n'
            out.setdefault(f'src/f_{place}.kova', []).append(text)
        if spare:  # nothing uses it
            out.setdefault('src/f_1.kova', []).append('const SPARE: u32 = 2\n')
        if more:
            out.setdefault('src/f_0.kova', []).insert(0, f'pub fn extra_{turn // 7}() u32 {{\n    return 0\n}}\n')
        files = {path: '\n'.join(texts) for path, texts in out.items()} | {
            'kova.toml': 'name = "moved"\nversion = "0.1.0"\n',
            'src/main.kova': 'fn main() {\n    var h = Holder{ all: List<Same>.from([Crate{ n: 1 }]) }\n    let first = mut h->at(0)\n    first.n = value_0()\n'
                             '    if h.at(0).n == 99 {\n        panic("bad")\n    }\n}\n',
            'src/run.test.kova': 'test "use" {\n    if value_1() == 99 {\n        panic("bad")\n    }\n}\n',
        }
        says = ('operand-type',) * broken + ('unused-constant',) * spare
        yield f'turn {turn}', files, says, None
        if turn and turn % 5 == 0:
            yield f'turn {turn}, made', files, (), 'test' if turn % 10 else 'build'
