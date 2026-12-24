"""A layered program (a core module most others import), rendered in each language, and an agent task's edits."""

from dataclasses import dataclass, replace
from functools import lru_cache
import random

from gen import MANIFESTS, MASK, line_count
import graph_native as native

HUB = 'hub'
# Units per layer above the hub, steps per unit. Every unit imports the hub; a unit above layer 1 also imports two
# units of the layer below; main imports every unit. Leaves (the top layer) are imported by main alone.
SIZES = {
    'hello': ((), 0),
    '1k': ((2, 1), 10),
    '10k': ((3, 3, 3), 41),
    '50k': ((10, 10, 10, 10, 9), 41),
}
EDITS = ('leaf',) * 12 + ('core',) * 4 + ('signature',) * 4
GITIGNORE = {'kova': 'kova-out/\n', 'go': 'buildcompare\n', 'rust': 'target/\n',
             'zig': '.zig-cache/\nzig-out/\n', 'cpp': 'build/\n',
             'blood': '.blood/\n/buildcompare\n'}

KOVA_HUB = """\
pub struct Record {
    pub key: u64,
    pub value: u64,
}

pub enum Operation {
    Add {
        amount: u64,
    },
    Scale {
        factor: u64,
    },
    Mix {
        bits: u64,
    },
}

pub fn (op: Operation).apply(value: u64) u64 {
    match op {
        Operation.Add => return value +% op.amount
        Operation.Scale => return value *% op.factor
        Operation.Mix => return value ^ op.bits ^ @mix@
    }
}

pub fn tune(@params@) u64 {
    return @tune_body@
}
"""
KOVA_LINK = """\

pub fn link(x: u64) u64 {
    return (x ^ @link@) *% @factor@
}
"""
KOVA_STEP = """
fn step_@i@(seed: u64) u64 {
    var rows = List<@q@Record>.new()
    var sums = Map<u64, u64>.new()
    var state: u64 = @dep@link(seed ^ @salt@)
    for key in 0..<16 {
        state = @q@Operation.Add{ amount: @offset@ }.apply(state)
        state = @q@Operation.Scale{ factor: @factor@ }.apply(state)
        let bucket: u64 = state & 7
        rows->push(@q@Record{ key: bucket, value: state ^ u64(key) })
    }
    for row in rows {
        let prior: u64 = sums.get(row.key) ?? 0
        let next: u64 = @q@Operation.Add{ amount: row.value }.apply(prior)
        sums->put(row.key, next)
    }
    var score: u64 = seed
    for key in 0..<8 {
        let value: u64 = sums.get(u64(key)) ?? 0
        let mixed: u64 = @q@Operation.Mix{ bits: u64(key) }.apply(value)
        score = @q@Operation.Add{ amount: mixed }.apply(score)
    }
    return score
}
"""
KOVA_TEST = """
test "evaluate repeats@n@" {
    testing::expect(evaluate(@arg@) == evaluate(@arg@))
}
"""

GO_HUB = """\
package hub

type Record struct {
    Key   uint64
    Value uint64
}

type OperationKind uint8

const (
    Add OperationKind = iota
    Scale
    Mix
)

type Operation struct {
    Kind    OperationKind
    Payload uint64
}

func (op Operation) Apply(value uint64) uint64 {
    switch op.Kind {
    case Add:
        return value + op.Payload
    case Scale:
        return value * op.Payload
    case Mix:
        return value ^ op.Payload ^ @mix@
    default:
        panic("unknown operation")
    }
}

func Tune(@params@) uint64 {
    return @tune_body@
}
"""
GO_LINK = """
func Link(x uint64) uint64 {
    return (x ^ @link@) * @factor@
}
"""
GO_STEP = """
func step@i@(seed uint64) uint64 {
    var rows []@q@Record
    sums := make(map[uint64]uint64)
    state := @dep@Link(seed ^ @salt@)
    for key := range uint64(16) {
        state = (@q@Operation{Kind: @q@Add, Payload: @offset@}).Apply(state)
        state = (@q@Operation{Kind: @q@Scale, Payload: @factor@}).Apply(state)
        bucket := state & 7
        rows = append(rows, @q@Record{Key: bucket, Value: state ^ key})
    }
    for _, row := range rows {
        prior := sums[row.Key]
        next := (@q@Operation{Kind: @q@Add, Payload: row.Value}).Apply(prior)
        sums[row.Key] = next
    }
    score := seed
    for key := range uint64(8) {
        value := sums[key]
        mixed := (@q@Operation{Kind: @q@Mix, Payload: key}).Apply(value)
        score = (@q@Operation{Kind: @q@Add, Payload: mixed}).Apply(score)
    }
    return score
}
"""
GO_TEST = """
func TestEvaluateRepeats@n@(t *testing.T) {
    if Evaluate(@arg@) != Evaluate(@arg@) {
        t.Fatal("evaluate is not deterministic")
    }
}
"""

RUST_HUB = """\
use std::collections::HashMap;

pub struct Record {
    pub key: u64,
    pub value: u64,
}

pub enum Operation {
    Add(u64),
    Scale(u64),
    Mix(u64),
}

impl Operation {
    pub fn apply(self, value: u64) -> u64 {
        match self {
            Self::Add(amount) => value.wrapping_add(amount),
            Self::Scale(factor) => value.wrapping_mul(factor),
            Self::Mix(bits) => value ^ bits ^ @mix@,
        }
    }
}

pub fn tune(@params@) -> u64 {
    @tune_body@
}
"""
RUST_LINK = """
pub fn link(x: u64) -> u64 {
    (x ^ @link@).wrapping_mul(@factor@)
}
"""
RUST_STEP = """
fn step_@i@(seed: u64) -> u64 {
    let mut rows = Vec::new();
    let mut sums = HashMap::new();
    let mut state = @dep@link(seed ^ @salt@);
    for key in 0..16 {
        state = Operation::Add(@offset@).apply(state);
        state = Operation::Scale(@factor@).apply(state);
        let bucket = state & 7;
        rows.push(Record { key: bucket, value: state ^ key });
    }
    for row in rows {
        let prior = sums.get(&row.key).copied().unwrap_or(0);
        let next = Operation::Add(row.value).apply(prior);
        sums.insert(row.key, next);
    }
    let mut score = seed;
    for key in 0..8 {
        let value = sums.get(&key).copied().unwrap_or(0);
        let mixed = Operation::Mix(key).apply(value);
        score = Operation::Add(mixed).apply(score);
    }
    score
}
"""
RUST_TEST = """
    #[test]
    fn evaluate_repeats@n@() {
        assert_eq!(@call@(@arg@), @call@(@arg@));
    }
"""
# The wide test, in main's package or crate when a unit has more than one test: it calls every unit in turn.
KOVA_WIDE = 'import std::testing\n@imports@\nfn chain(seed: u64) u64 {\n    var score: u64 = seed\n@calls@    return score\n}\n\ntest "every unit" {\n    testing::expect(chain(7) == chain(7))\n}\n'
GO_WIDE = 'package main\n\nimport (\n    "testing"\n\n@imports@)\n\nfunc chain(seed uint64) uint64 {\n    score := seed\n@calls@    return score\n}\n\nfunc TestEveryUnit(t *testing.T) {\n    if chain(7) != chain(7) {\n        t.Fatal("the units are not deterministic")\n    }\n}\n'
RUST_WIDE = '\n#[cfg(test)]\nmod tests {\n    fn chain(seed: u64) -> u64 {\n        let mut score = seed;\n@calls@        score\n    }\n\n    #[test]\n    fn every_unit() {\n        assert_eq!(chain(7), chain(7));\n    }\n}\n'


def tests(lane, unit, count):
    """A unit's tests: `count` determinism checks of `evaluate`, each on its own input. One test keeps the
    original spelling."""
    def one(template, i, **values):
        return render(template, n=f' {i}' if lane == 'kova' and i else f'_{i}' if lane == 'rust' and i
                      else str(i) if i else '', arg=7 + i, **values)
    if lane == 'kova':
        return 'import std::testing\n' + ''.join(one(KOVA_TEST, i) for i in range(count))
    if lane == 'go':
        return f'package {unit}\n\nimport "testing"\n' + ''.join(one(GO_TEST, i) for i in range(count))
    return ('\n#[cfg(test)]\nmod tests {' + ''.join(one(RUST_TEST, i, call='super::evaluate') for i in range(count))
            + '}\n')


# Per lane: hub body, link, step, evaluate opening, step call, tune call, closing, qualifier and the tune variants.
SYNTAX = {
    'kova': dict(hub=KOVA_HUB, link=KOVA_LINK, step=KOVA_STEP,
                 begin='\npub fn evaluate(seed: u64) u64 {\n    var score: u64 = seed ^ @entry@\n',
                 call='    score = step_@i@(score)\n', tune='    score = hub::tune(@args@)\n',
                 end='    return score\n}\n', q='@unit@::', params=('x: u64', 'x: u64, bias: u64'),
                 body=('x ^ @tune@', '(x ^ @tune@) +% bias')),
    'go': dict(hub=GO_HUB, link=GO_LINK, step=GO_STEP,
               begin='\nfunc Evaluate(seed uint64) uint64 {\n    score := seed ^ @entry@\n',
               call='    score = step@i@(score)\n', tune='    score = hub.Tune(@args@)\n',
               end='    return score\n}\n', q='@unit@.', params=('x uint64', 'x uint64, bias uint64'),
               body=('x ^ @tune@', '(x ^ @tune@) + bias')),
    'rust': dict(hub=RUST_HUB, link=RUST_LINK, step=RUST_STEP,
                 begin='\npub fn evaluate(seed: u64) -> u64 {\n    let mut score = seed ^ @entry@;\n',
                 call='    score = step_@i@(score);\n', tune='    score = hub::tune(@args@);\n',
                 end='    score\n}\n', q='@unit@::', params=('x: u64', 'x: u64, bias: u64'),
                 body=('x ^ @tune@', '(x ^ @tune@).wrapping_add(bias)')),
    'zig': dict(hub=native.ZIG_HUB, link=native.ZIG_LINK, step=native.ZIG_STEP,
                begin='\npub fn evaluate(seed: u64) !u64 {\n    var score = seed ^ @entry@;\n',
                call='    score = try step_@i@(score);\n', tune='    score = mod_hub.tune(@args@);\n',
                end='    return score;\n}\n', q='mod_@unit@.', params=('x: u64', 'x: u64, bias: u64'),
                body=('x ^ @tune@', '(x ^ @tune@) +% bias')),
    'cpp': dict(hub=native.CPP_HUB, link=native.CPP_LINK, step=native.CPP_STEP,
                begin='\nstd::uint64_t evaluate(std::uint64_t seed) {\n    auto score = seed ^ @entry@;\n',
                call='    score = step_@i@(score);\n', tune='    score = hub::tune(@args@);\n',
                end='    return score;\n}\n', q='@unit@::', params=('std::uint64_t x', 'std::uint64_t x, std::uint64_t bias'),
                body=('x ^ @tune@', '(x ^ @tune@) + bias')),
    'blood': dict(hub=native.BLOOD_HUB, link=native.BLOOD_LINK, step=native.BLOOD_STEP,
                  begin='\npub fn evaluate(seed: u64) -> u64 {\n    let score = seed ^ @entry@\n',
                  call='    score = step_@i@(score)\n', tune='    score = buildcompare.hub.tune(@args@)\n',
                  end='    score\n}\n', q='buildcompare.@unit@.', params=('x: u64', 'x: u64, bias: u64'),
                  body=('x ^ @tune@', '(x ^ @tune@).wrapping_add(bias)')),
}
LANGUAGES = tuple(SYNTAX)


def render(text, **values):
    for name, value in values.items():
        text = text.replace(f'@{name}@', str(value))
    return text


@dataclass(frozen=True)
class Step:
    salt: int
    offset: int
    factor: int


@dataclass(frozen=True)
class Unit:
    name: str
    layer: int
    deps: tuple[str, ...]  # what its steps call `link` of, in turn; the hub's own steps call its own
    entry: int
    link: int
    factor: int
    steps: tuple[Step, ...]
    linked: bool  # whether another unit calls its `link`; a leaf has none


@dataclass(frozen=True)
class Tune:
    value: int
    bias: int | None  # None: the one-parameter signature


@dataclass(frozen=True)
class Graph:
    size: str
    initial: int
    mix: int
    tune: Tune
    units: tuple[Unit, ...]  # the hub first, then layer by layer
    tests: int = 1  # per unit; above 1, main also gets the wide test

    @classmethod
    def seeded(cls, size, seed, tests=1):
        if not 0 <= seed < 1 << 30:
            raise ValueError('seed out of range')
        if tests < 1:
            raise ValueError('a unit needs a test')
        layers, steps = SIZES[size]
        rng = random.Random(seed)

        def salt(slot):
            # An odd multiplier permutes 48-bit values: no salt reuse across seeds or slots.
            return ((seed << 16 | slot) * 0x9E3779B1) % (1 << 48)

        def unit(index, name, layer, deps):
            base = 16 + 64 * index
            return Unit(name, layer, deps, salt(base), salt(base + 1), rng.randrange(3, 1 << 16, 2), tuple(
                Step(salt(base + 2 + i), rng.randrange(1, 256), rng.randrange(3, 256, 2)) for i in range(steps)),
                layer < len(layers))

        units = [unit(0, HUB, 0, (HUB,))] if layers else []
        below = []
        for layer, width in enumerate(layers, 1):
            names = [f'u{len(units) + i:02}' for i in range(width)]
            for i, name in enumerate(names):
                deps = (HUB,) + tuple(dict.fromkeys(below[(i + j) % len(below)] for j in range(2 if below else 0)))
                units.append(unit(len(units), name, layer, deps))
            below = names
        return cls(size, salt(0), salt(1), Tune(salt(2), None), tuple(units), tests)

    @property
    def test_count(self):
        return len(self.units) * self.tests + (self.tests > 1) if self.units else 1

    def unit(self, name):
        return next(u for u in self.units if u.name == name)

    @property
    def leaves(self):
        top = max(u.layer for u in self.units)
        return [u for u in self.units if u.layer == top]

    def checksum(self):
        if not self.units:
            return self.initial
        links = {u.name: u for u in self.units}

        def link(name, x):
            u = links[name]
            return ((x ^ u.link) * u.factor) & MASK

        score = self.initial
        for u in self.units:
            score ^= u.entry
            for i, step in enumerate(u.steps):
                state, bins = link(u.deps[i % len(u.deps)], score ^ step.salt), [0] * 8
                for key in range(16):
                    state = ((state + step.offset) * step.factor) & MASK
                    bins[state & 7] += state ^ key
                # The score starts from the step's input. The 16 states are the input times odd factors plus
                # constants, so their sum alone multiplies the input by a multiple of 16 and drops its top bits:
                # after about a dozen steps the result no longer depends on an earlier step or an edit to it.
                score = (score + sum((value & MASK) ^ key ^ self.mix for key, value in enumerate(bins))) & MASK
            if u.layer == 1:
                score ^= self.tune.value
                if self.tune.bias is not None:
                    score = (score + self.tune.bias) & MASK
        return score

    def sources(self, lane):
        """{relative path: text} of the whole project, tests included."""
        out = {'.gitignore': GITIGNORE[lane]}
        if lane in MANIFESTS:
            name, text = MANIFESTS[lane]
            out[name] = text
        out.update(main_source(lane, self))
        for u in self.units:
            out.update(unit_source(lane, u, self.mix, self.tune if u.layer <= 1 else None, self.tests))
        return out

    def task_edits(self, seed):
        """The 20 programs an agent task passes through, in order: (kind, graph) per edit. Each prints a checksum other
        than the one before, so a stale binary fails the output check."""
        rng = random.Random(seed)
        kinds = list(EDITS)
        rng.shuffle(kinds)
        graph, out, core, checksum = self, [], rng.randrange(2), self.checksum()
        for kind in kinds:
            delta = rng.randrange(1, 1 << 20)
            if not graph.units:
                graph = replace(graph, initial=graph.initial + delta)
            elif kind == 'signature':
                bias = None if graph.tune.bias is not None else rng.randrange(1, 1 << 20)
                graph = replace(graph, tune=Tune(graph.tune.value + delta, bias))
            else:
                core ^= kind == 'core'
                if kind == 'core' and core:
                    # The body of a small function every unit calls.
                    graph = graph.with_unit(replace(graph.units[0], link=graph.units[0].link + delta))
                else:
                    u = graph.units[0] if kind == 'core' else rng.choice(graph.leaves)
                    i = rng.randrange(len(u.steps))
                    steps = list(u.steps)
                    steps[i] = replace(steps[i], offset=steps[i].offset + delta)
                    graph = graph.with_unit(replace(u, steps=tuple(steps)))
            if (after := graph.checksum()) == checksum:
                raise ValueError(f'task seed {seed}: edit {len(out) + 1} ({kind}) leaves the checksum {checksum}')
            checksum = after
            out.append((kind, graph))
        return out

    def with_unit(self, unit):
        return replace(self, units=tuple(unit if u.name == unit.name else u for u in self.units))


def main_source(lane, graph):
    if lane == 'zig':
        return {'build.zig': native.ZIG_BUILD, **native.zig_main(graph)}
    if lane == 'cpp':
        return native.cpp_main(graph)
    if lane == 'blood':
        return native.blood_main(graph)
    names = [u.name for u in graph.units]
    wide = bool(names) and graph.tests > 1
    if lane == 'kova':
        main = {'src/main.kova': 'import std\nimport std::stdout\n'
                + ''.join(f'import buildcompare::{n}\n' for n in names)
                + f'\nfn main(io: std::Io) !std::IoError {{\n    {"var" if names else "let"} score: u64 = {graph.initial}\n'
                + ''.join(f'    score = {n}::evaluate(score)\n' for n in names)
                + '    try stdout::print("${score}\\n", io)\n}\n'}
        if not names:  # `kova test` fails a selection with no test.
            main['src/main.test.kova'] = 'import std::testing\n\ntest "it builds" {\n    testing::expect(true)\n}\n'
        elif wide:
            main['src/main.test.kova'] = render(
                KOVA_WIDE, imports=''.join(f'import buildcompare::{n}\n' for n in names),
                calls=''.join(f'    score = {n}::evaluate(score)\n' for n in names))
        return main
    if lane == 'go':
        imports = ''.join(f'    "example.org/buildcompare/{n}"\n' for n in names)
        main = {'main.go': 'package main\n\nimport (\n    "fmt"\n' + ('\n' if names else '') + imports
                + f')\n\nfunc main() {{\n    score := uint64({graph.initial})\n'
                + ''.join(f'    score = {n}.Evaluate(score)\n' for n in names)
                + '    fmt.Println(score)\n}\n'}
        if wide:
            main['main_test.go'] = render(GO_WIDE, imports=imports,
                                          calls=''.join(f'    score = {n}.Evaluate(score)\n' for n in names))
        return main
    return {'src/main.rs': ''.join(f'mod {n};\n' for n in names)
            + f'\nfn main() {{\n    let {"mut " if names else ""}score: u64 = {graph.initial};\n'
            + ''.join(f'    score = {n}::evaluate(score);\n' for n in names)
            + '    println!("{score}");\n}\n'
            + (render(RUST_WIDE, calls=''.join(f'        score = crate::{n}::evaluate(score);\n' for n in names))
               if wide else '' if names else tests('rust', None, 1).replace('super::evaluate(7)', '1'))}


@lru_cache(maxsize=4096)
def unit_source(lane, unit, mix, tune, count):
    s = SYNTAX[lane]
    hub = unit.name == HUB
    q = '' if hub else render(s['q'], unit=HUB)
    deps = [d for d in unit.deps if d != unit.name]
    text = ''
    if lane == 'zig':
        text = 'const std = @import("std");\n' + native.zig_imports(deps)
    elif lane == 'cpp':
        text = (native.cpp_includes([unit.name, *deps]) + '\n#include <unordered_map>\n#include <vector>\n'
                + f'\nnamespace {unit.name} {{\n')
    if hub:
        arity = tune.bias is not None
        text += render(s['hub'], mix=mix, params=s['params'][arity], tune_body=render(s['body'][arity], tune=tune.value))
    elif lane not in ('zig', 'cpp'):
        if lane == 'kova':
            text = ''.join(f'import buildcompare::{d}\n' for d in deps)
        elif lane == 'blood':
            text = f'namespace buildcompare.{unit.name}\n'
        elif lane == 'go':
            text = (f'package {unit.name}\n\nimport (\n'
                    + ''.join(f'    "example.org/buildcompare/{d}"\n' for d in deps) + ')\n')
        else:
            text = ('use std::collections::HashMap;\n\nuse crate::hub::{self, Operation, Record};\n'
                    + ''.join(f'use crate::{d};\n' for d in deps if d != HUB))
    if unit.linked:
        text += render(s['link'], link=unit.link, factor=unit.factor)
    for i, step in enumerate(unit.steps):
        dep = unit.deps[i % len(unit.deps)]
        text += render(s['step'], i=i, q=q, dep='' if dep == unit.name else render(s['q'], unit=dep), **vars(step))
    text += render(s['begin'], entry=unit.entry) + ''.join(render(s['call'], i=i) for i in range(len(unit.steps)))
    if unit.layer == 1:
        text += render(s['tune'], args='score' if tune.bias is None else f'score, {tune.bias}')
    text += s['end']
    if lane == 'kova':
        return {f'src/{unit.name}/{unit.name}.kova': text,
                f'src/{unit.name}/{unit.name}.test.kova': tests(lane, unit.name, count)}
    if lane == 'go':
        return {f'{unit.name}/{unit.name}.go': text, f'{unit.name}/{unit.name}_test.go': tests(lane, unit.name, count)}
    if lane == 'blood':
        return {f'{unit.name}.blood': text, f'{unit.name}_tests.blood': native.blood_tests(unit.name, count)}
    if lane == 'zig':
        return {f'src/{unit.name}.zig': text + native.zig_tests(count)}
    if lane == 'cpp':
        types = render(native.CPP_HUB_TYPES, params=s['params'][arity]) if hub else None
        return {f'src/{unit.name}.hpp': native.cpp_header(unit, types), f'src/{unit.name}.cpp': text + '}\n'}
    return {f'src/{unit.name}.rs': text + tests(lane, unit.name, count)}


def source_lines(sources):
    return sum(line_count(text) for name, text in sources.items()
               if name not in ('build.zig', 'package.blood')
               and name.endswith(('.kova', '.go', '.rs', '.zig', '.hpp', '.cpp', '.blood')))


if __name__ == '__main__':
    import sys
    for size in SIZES:
        g = Graph.seeded(size, 1611)
        print(size, {lane: source_lines(g.sources(lane)) for lane in LANGUAGES}, g.checksum(), file=sys.stderr)
