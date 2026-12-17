# Deferred-body slice

The slice replays each recorded check of a fixture against the existing compiler's seams. `walk` checks, seals and lowers; `receipt` also compares diagnostics, typed-local edits, checked rows and lowered graphs. It fails when a comparison differs, a row is unmatched or a required target is missing.

Add a fixture under [`fixtures/`](fixtures) with its program, its README and any recording flags or row expectations in `fixture.toml`. [`generate.py`](generate.py) discovers fixtures automatically and documents their layout and options. Put fixture-specific code rules in the corresponding area module; don't register new fixtures in the driver.

| Area | Rules and comparison notes |
| --- | --- |
| Shared inputs and comparisons | [common](src/common/README.md) |
| Calls, generics and witnesses | [calls](src/calls/README.md) |
| C checking and publication | [c_checking](src/c_checking/README.md) |
| Concurrency and effects | [concurrency](src/concurrency/README.md) |
| Control flow, tests and reach | [control](src/control/README.md) |
| Habits | [habits](src/habits/README.md) |
| Ownership, borrows and places | [ownership](src/ownership/README.md) |
| Fact sealing | [seal](src/seal/README.md) |
| Lowering and graph comparisons | [lowering](src/lowering/README.md) |

A refused fixture may include other modules that provide records and comparison signatures for lookup. The driver checks only the root file's bodies. Each package's notes should say what it checks and what remains outside the slice.

From the repository root, with a host install built from this tree and its C reader archive:

```sh
work=$(mktemp -d)
python3 compiler/tests/body_slice/generate.py "$work/in" | while read -r name program flags; do
    python3 -B tools/selfhost/seam_fixtures.py $flags zig-out/bin/kova "$program" "$work/$name"
done
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/body_slice
probe=$PWD/compiler/tests/body_slice/kova-out/release/body_slice
(ulimit -s 128; "$probe" receipt zig-out/bin/kova-runtime/std-prefix.image lib/std "$work/in" "$work"/*/one)
rm -r -- "$work"
```

`tools/test.py fast` runs the same at four operators (`generate.py --depth 4 --fast`), leaving out the fixtures whose `fixture.toml` sets `fast = false`, recorded by a ReleaseFast compiler of the same Zig sources (`tools/selfhost/receipts.py`). The 128 KiB limit applies to command entry; `main` enters the pipeline through one real I/O task. Checker, fact sealing and lowering keep traversal turns on separate bounded-retention worklists. A large body can grow those worklists for its duration.
