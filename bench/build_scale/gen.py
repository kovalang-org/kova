#!/usr/bin/env python3
"""Generate a self-contained, seeded Kova build workload under bench/out/.

Run it again before each measurement by hand: it regenerates a package that differs from what this
generator writes now, and leaves an identical one alone.
"""

import argparse
from pathlib import Path
import random
import shutil

OUT = Path(__file__).resolve().parents[1] / "out"
HEADER = """\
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
        Operation.Mix => return value ^ op.bits
    }
}
"""

STAGE = """\

fn step_N(seed: u64) u64 {
    var rows = List<Record>.new()
    var sums = Map<u64, u64>.new()
    var state: u64 = seed ^ SALT
    for key in 0..<16 {
        state = Operation.Add{ amount: OFFSET }.apply(state)
        state = Operation.Scale{ factor: FACTOR }.apply(state)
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


def reference(seed, salt, offset, factor):
    mask = 2**64 - 1
    state = seed ^ salt
    sums = [0] * 8
    for key in range(16):
        state = ((state + offset) * factor) & mask
        sums[state & 7] += state ^ key
    return sum((value & mask) ^ key for key, value in enumerate(sums)) & mask


def module(rng, stages):
    text = HEADER
    expected = 17
    for i in range(stages):
        salt, offset, factor = rng.randrange(1, 65536), rng.randrange(1, 256), rng.randrange(3, 256, 2)
        expected = reference(expected, salt, offset, factor)
        text += (STAGE.replace("step_N", f"step_{i}")
                .replace("SALT", str(salt)).replace("OFFSET", str(offset)).replace("FACTOR", str(factor)))
    text += "\npub fn evaluate(seed: u64) u64 {\n    var score: u64 = seed\n"
    text += "".join(f"    score = step_{i}(score)\n" for i in range(stages))
    return text + "    return score\n}\n", expected


def root_source(modules):
    return ("import std\nimport std::stdout\n"
            + "".join(f"import scale::{name}\n" for name in modules)
            + "\nfn main(io: std::Io) !std::IoError {\n    var score: u64 = 1\n"
            + "".join(f"    score = {name}::evaluate(score)\n" for name in modules)
            + '    try stdout::print("${score}\\n", io)\n}\n')


def sources(size, seed):
    files = {}
    rng = random.Random(seed)
    total = root_source([]).count("\n")
    while size - total >= 80:
        name = f"m{len(files):03d}"
        test = (f"import scale::{name}\nimport std::testing\n\n"
                + 'test "deterministic evaluation NAME" {\n'
                + f"    testing::expect({name}::evaluate(17) == u64(EXPECTED))\n}}\n")
        base = HEADER.count("\n") + 5 + test.count("\n") + 2  # root import + call
        per_stage = STAGE.count("\n") + 1  # plus call in evaluate
        stages = min(32, (size - total - base) // per_stage)
        if stages < 1:
            break
        text, expected = module(rng, stages)
        test = test.replace("EXPECTED", str(expected)).replace("NAME", name)
        total += text.count("\n") + test.count("\n") + 2
        files[name] = (text, test)
    main = root_source(files)
    if total < size:
        # Preserve the requested line count even when the formatter refills prose.
        main += "\n" + "//\n" * (size - total - 1)
    yield "main.kova", main
    for name, (text, test) in files.items():
        yield f"{name}/stages.kova", text
        # Keep tests beside main so they exercise the publicly imported module.
        yield f"{name}.test.kova", test


MANIFEST = 'name = "scale"\nversion = "0.1.0"\n'


def files(lines, seed):
    """The package's files by relative path."""
    package = {"kova.toml": MANIFEST, **{f"src/{name}": text for name, text in sources(lines, seed)}}
    total = sum(text.count("\n") for name, text in package.items() if name.startswith("src/"))
    assert total == lines, total
    return package


def write_package(output, lines, seed):
    output.mkdir(parents=True)
    for name, text in files(lines, seed).items():
        path = output / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text, encoding="utf-8")


def refresh(output, lines, seed):
    """Write the package at output, replacing an earlier one unless it already holds exactly these files.

    A kept package goes stale when this generator changes and drifts when a development build rewrites
    its sources; either way it may no longer compile, and a measurement would time the failed build.
    What a build writes under kova-out/ is not compared. Returns what was done, for the caller to print.
    """
    want = files(lines, seed)
    if not output.exists():
        write_package(output, lines, seed)
        return f"{output}: written"
    manifest = output / "kova.toml"
    if not manifest.is_file() or manifest.read_text(encoding="utf-8") != MANIFEST:
        raise ValueError(f"{output} exists and is not a generated build_scale package")
    have = {name for path in output.rglob("*") if path.is_file()
            and not (name := path.relative_to(output).as_posix()).startswith("kova-out/")}
    differ = sorted(name for name in have | want.keys()
                    if name not in have & want.keys() or (output / name).read_bytes() != want[name].encode())
    if not differ:
        return f"{output}: up to date"
    shutil.rmtree(output)
    write_package(output, lines, seed)
    more = f" and {len(differ) - 1} more" if len(differ) > 1 else ""
    return f"{output}: was stale ({differ[0]}{more} differed); regenerated"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("lines", type=int, choices=(10000, 30000, 100000))
    parser.add_argument("output", type=Path)
    parser.add_argument("--seed", type=int, default=964)
    args = parser.parse_args()
    output = args.output.resolve()
    if not output.is_relative_to(OUT.resolve()) or output == OUT.resolve():
        parser.error("output must be a subdirectory of bench/out/")
    try:
        print(refresh(output, args.lines, args.seed))
    except ValueError as e:
        parser.error(str(e))


if __name__ == "__main__":
    main()
