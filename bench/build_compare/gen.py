"""One build_scale-style workload rendered in Kova, Go and Rust."""

from dataclasses import dataclass
from pathlib import Path
import random

LANES = ('kova', 'go', 'rust')
MASK = (1 << 64) - 1
UNITS = tuple(f'unit{i:02}' for i in range(10))

KOVA_UNIT = """\
struct Record {
    key: u64,
    value: u64,
}

enum Operation {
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

fn (op: Operation).apply(value: u64) u64 {
    match op {
        Operation.Add => return value +% op.amount
        Operation.Scale => return value *% op.factor
        Operation.Mix => return value ^ op.bits ^ @mix@
    }
}
"""
KOVA_STEP = """
fn step_@i@(seed: u64) u64 {
    var rows = List<Record>.new()
    var sums = Map<u64, u64>.new()
    var state: u64 = seed ^ @salt@
    for key in 0..<16 {
        state = Operation.Add{ amount: @offset@ }.apply(state)
        state = Operation.Scale{ factor: @factor@ }.apply(state)
        let bucket: u64 = state & 7
        rows->push(Record{ key: bucket, value: state ^ u64(key) })
    }
    for row in rows {
        let prior: u64 = sums.get(row.key) ?? 0
        let next: u64 = Operation.Add{ amount: row.value }.apply(prior)
        sums->put(row.key, next)
    }
    var score: u64 = 0
    for key in 0..<8 {
        let value: u64 = sums.get(u64(key)) ?? 0
        let mixed: u64 = Operation.Mix{ bits: u64(key) }.apply(value)
        score = Operation.Add{ amount: mixed }.apply(score)
    }
    return score
}
"""
GO_UNIT = """\
package @unit@

type record struct {
    key   uint64
    value uint64
}

type operationKind uint8

const (
    add operationKind = iota
    scale
    mix
)

type operation struct {
    kind    operationKind
    payload uint64
}

func (op operation) apply(value uint64) uint64 {
    switch op.kind {
    case add:
        return value + op.payload
    case scale:
        return value * op.payload
    case mix:
        return value ^ op.payload ^ @mix@
    default:
        panic("unknown operation")
    }
}
"""
GO_STEP = """
func step@i@(seed uint64) uint64 {
    var rows []record
    sums := make(map[uint64]uint64)
    state := seed ^ @salt@
    for key := range uint64(16) {
        state = (operation{kind: add, payload: @offset@}).apply(state)
        state = (operation{kind: scale, payload: @factor@}).apply(state)
        bucket := state & 7
        rows = append(rows, record{key: bucket, value: state ^ key})
    }
    for _, row := range rows {
        prior := sums[row.key]
        next := (operation{kind: add, payload: row.value}).apply(prior)
        sums[row.key] = next
    }
    var score uint64
    for key := range uint64(8) {
        value := sums[key]
        mixed := (operation{kind: mix, payload: key}).apply(value)
        score = (operation{kind: add, payload: mixed}).apply(score)
    }
    return score
}
"""
RUST_UNIT = """\
use std::collections::HashMap;

struct Record {
    key: u64,
    value: u64,
}

enum Operation {
    Add(u64),
    Scale(u64),
    Mix(u64),
}

impl Operation {
    fn apply(self, value: u64) -> u64 {
        match self {
            Self::Add(amount) => value.wrapping_add(amount),
            Self::Scale(factor) => value.wrapping_mul(factor),
            Self::Mix(bits) => value ^ bits ^ @mix@,
        }
    }
}
"""
RUST_STEP = """
fn step_@i@(seed: u64) -> u64 {
    let mut rows = Vec::new();
    let mut sums = HashMap::new();
    let mut state = seed ^ @salt@;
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
    let mut score = 0;
    for key in 0..8 {
        let value = sums.get(&key).copied().unwrap_or(0);
        let mixed = Operation::Mix(key).apply(value);
        score = Operation::Add(mixed).apply(score);
    }
    score
}
"""

MANIFESTS = {
    'kova': ('kova.toml', 'name = "buildcompare"\nversion = "0.1.0"\n'),
    'go': ('go.mod', 'module example.org/buildcompare\n\ngo 1.26\n'),
    'rust': ('Cargo.toml', '[package]\nname = "buildcompare"\nversion = "0.1.0"\nedition = "2024"\n'),
}
TEMPLATES = {
    'kova': (KOVA_UNIT, KOVA_STEP, 'pub fn evaluate(seed: u64) u64 {\n    var score: u64 = seed ^ @entry@\n',
             '    score = step_@i@(score)\n', '    return score\n}\n', 'src/@unit@/stages.kova'),
    'go': (GO_UNIT, GO_STEP, 'func Evaluate(seed uint64) uint64 {\n    score := seed ^ @entry@\n',
           '    score = step@i@(score)\n', '    return score\n}\n', '@unit@/stages.go'),
    'rust': (RUST_UNIT, RUST_STEP, 'pub fn evaluate(seed: u64) -> u64 {\n    let mut score = seed ^ @entry@;\n',
             '    score = step_@i@(score);\n', '    score\n}\n', 'src/@unit@.rs'),
}
EDIT_UNIT = UNITS[-1]
EDIT_STEP = 39


def render(text, **values):
    for name, value in values.items():
        text = text.replace(f'@{name}@', str(value))
    return text


def line_count(text):
    # All generated languages use // for line comments; no block comments are emitted.
    return sum(bool(line.strip()) and not line.lstrip().startswith('//') for line in text.splitlines())


def main_source(lane, initial):
    if lane == 'kova':
        return ('src/main.kova', 'import std\nimport std::stdout\n'
                + ''.join(f'import buildcompare::{unit}\n' for unit in UNITS)
                + f'\nfn main(io: std::Io) !std::IoError {{\n    var score: u64 = {initial}\n'
                + ''.join(f'    score = {unit}::evaluate(score)\n' for unit in UNITS)
                + '    try stdout::print("${score}\\n", io)\n}\n')
    if lane == 'go':
        return ('main.go', 'package main\n\nimport (\n    "fmt"\n\n'
                + ''.join(f'    "example.org/buildcompare/{unit}"\n' for unit in UNITS)
                + f')\n\nfunc main() {{\n    score := uint64({initial})\n'
                + ''.join(f'    score = {unit}.Evaluate(score)\n' for unit in UNITS)
                + '    fmt.Println(score)\n}\n')
    return ('src/main.rs', ''.join(f'mod {unit};\n' for unit in UNITS)
            + f'\nfn main() {{\n    let mut score = {initial};\n'
            + ''.join(f'    score = {unit}::evaluate(score);\n' for unit in UNITS)
            + '    println!("{score}");\n}\n')


@dataclass(frozen=True)
class Step:
    salt: int
    offset: int
    factor: int


@dataclass(frozen=True)
class Unit:
    mix: int
    entry: int
    steps: tuple[Step, ...]


@dataclass(frozen=True)
class Program:
    initial: int
    units: tuple[Unit, ...]

    @classmethod
    def seeded(cls, seed):
        if not 0 <= seed < 1 << 38:
            raise ValueError('seed out of range')
        rng = random.Random(seed)

        def salt(slot):
            # An odd multiplier permutes 48-bit values: no salt reuse across seeds or slots.
            return ((seed * 1024 + slot) * 0x9E3779B1) % (1 << 48)

        def unit(index):
            base = 1 + 64 * index
            return Unit(salt(base), salt(base + 1), tuple(
                Step(salt(base + 2 + step), rng.randrange(1, 256), rng.randrange(3, 256, 2))
                for step in range(41 if index < 4 else 40)))

        return cls(salt(0), tuple(unit(index) for index in range(len(UNITS))))

    def checksum(self, edited):
        score = self.initial
        for name, unit in zip(UNITS, self.units, strict=True):
            score ^= unit.entry
            for i, step in enumerate(unit.steps):
                offset = step.offset + int(edited and name == EDIT_UNIT and i == EDIT_STEP)
                state, bins = score ^ step.salt, [0] * 8
                for key in range(16):
                    state = ((state + offset) * step.factor) & MASK
                    bins[state & 7] += state ^ key
                score = sum((value & MASK) ^ key ^ unit.mix for key, value in enumerate(bins)) & MASK
        return score

    def sources(self, lane):
        yield main_source(lane, self.initial)
        header, body, begin, call, end, path = TEMPLATES[lane]
        for name, unit in zip(UNITS, self.units, strict=True):
            yield render(path, unit=name), (
                render(header, unit=name, mix=unit.mix)
                + ''.join(render(body, i=i, **vars(step)) for i, step in enumerate(unit.steps))
                + '\n' + render(begin, entry=unit.entry)
                + ''.join(render(call, i=i) for i in range(len(unit.steps))) + end)

    def write(self, root: Path, lane):
        root.mkdir(parents=True)
        manifest, contents = MANIFESTS[lane]
        (root / manifest).write_text(contents)
        source = {}
        for name, text in self.sources(lane):
            path = root / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
            source[path] = text
        return source

    def edit(self, lane, source):
        _, body, _, _, _, name = TEMPLATES[lane]
        anchor = next(line for line in body.splitlines() if '@offset@' in line)
        step = self.units[UNITS.index(EDIT_UNIT)].steps[EDIT_STEP]
        path, = (p for p in source if p.as_posix().endswith('/' + render(name, unit=EDIT_UNIT)))
        # Offsets can repeat. Locate the step by its unique salt line and edit only its add.
        before = render(body, i=EDIT_STEP, **vars(step))
        after = before.replace(render(anchor, offset=step.offset), render(anchor, offset=step.offset + 1), 1)
        assert before != after and source[path].count(before) == 1
        source[path] = source[path].replace(before, after, 1)
        path.write_text(source[path])
