# Deferred-body slice

The slice checks every function of a one-file package, in declaration order, against the existing compiler's recorded seams. `generate.py` writes two pairs of packages.

- `branch.kova` (`small`, `accept`, `reject`): one ordinary private body containing scalar wrapping arithmetic, a branch, an empty record held for its cleanup, and a scalar return. The success and rejection inputs have the same function span. The rejection changes the last operand to a misspelled constant after the body has staged the scoped owner and checked the inner spine. It checks that the erred body is published with its partial work (its locals and the error expression), without facts, and that lowering skips it; the next job then uses the same compilation and lowering workspaces.
- `locals.kova` (`statements`, `statements-reject`): bodies with typed and untyped `let` and `var` locals, plain and compound assignments, `else if` chains, blocks that declare the same name, a `hold` block with locals, a `return` without a value, and code after a statement that always leaves. The accepted package also has the warnings about a local never read, a `var` that never changes and code that can't be reached. Each body of the rejected package has one error: a local that shadows a parameter, an assignment to a `let` and to a parameter, a name used after its block ended, Go's `:=`, `let _`, a name not in `snake_case`, a misspelled constant after an assignment, an assignment to a constant and to a name never declared, and a missing `return`.

Inputs come from the existing compiler's recorded seams, not from the source text: `front-N.ksf` gives the source snapshot, `front-N.ksd` the file scopes, local signatures and type names, and `core-0.ksc` (accepted checks only) the image's prefix sizes and planning options. The driver joins each function's recorded signature to its declaration by the name's offset. A refused build runs two checks: the first stops at the first body with an error, the second checks every body; the driver replays each. The lowering entry's lanes are the signature's scalar lanes and the caller's site pointer; the graph's check, copy and trace settings come from the recorded options; the cleanup runner and drop step are Plan's bindings, read from the recorded `graphs.tsv`.

`walk` only checks, seals and lowers. `receipt` also compares, byte for byte:

- the diagnostics and edits of each check with its `front-N.tsv`, in its row format: errors first, then, for a body without one, its warnings;
- each accepted body's checked-image function row (declaration fields, locals, inline statements, then every expression, location, the fact packet and its template as objects) with the row of `core-0.ksc` that has the same body key, matching object references as a bijection between the two numberings;
- each lowered body's verified graph with its pre-optimisation frame in `graphs.rows`, with the frame's ABI prototypes taken from the recording (Plan's output).

Some compared bytes are not the port's own results. The function's image slot is the matched row's position after the prefix functions. The row writer spells the declaration's identity by the existing compiler's rules, and writes the fields this slice does not model as these bodies have them: declaration flags, local flags other than `mutable`, and expression intents. The ABI prototypes come from the recording. A wrong rule or constant still shows as a difference, but agreement there checks the writer, not the checker. A port that computes one of these fields writes its own value.

It counts what it compares, on both sides. A function outside the slice (a method, `main`) is skipped and named with its reason; a recorded function row of another package (an instance `std` gives) is skipped; any other recorded row no function matches is unmatched, as is a published body with no recorded row. A body whose statements lowering does not take yet (a local of plain data, an assignment, an `else if`, a function that returns nothing) is named and its graph frame skipped. Each recorded pre-optimisation frame is compared, skipped as generated (an entry, a display or cleanup routine), as another package's or as a function of the file not lowered here, or else unmatched; a lowered body with no recorded frame is unmatched too. `receipt` fails when a comparison differs or anything is unmatched. A rejected body is published erred, without facts, and not lowered; its checked rows have no recording, since a refused check writes no image. Set `KOVA_SLICE_FRAME=PATH` to write a differing graph frame for inspection. From the repository root, with a host install built from this tree and its C reader archive:

```sh
work=$(mktemp -d)
python3 compiler/tests/body_slice/generate.py "$work/in"
for leaf in small accept; do
    python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova "$work/in/$leaf/branch.kova" "$work/$leaf"
done
python3 -B tools/selfhost/seam_fixtures.py --invalid zig-out/bin/kova "$work/in/reject/branch.kova" "$work/reject"
python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova "$work/in/statements/locals.kova" "$work/statements"
python3 -B tools/selfhost/seam_fixtures.py --invalid zig-out/bin/kova "$work/in/statements-reject/locals.kova" "$work/statements-reject"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/body_slice
probe=$PWD/compiler/tests/body_slice/kova-out/release/body_slice
(ulimit -s 128; "$probe" receipt "$work"/{small,reject,accept,statements,statements-reject}/one)
rm -r -- "$work"
```

`tools/test.py fast` runs the four small controls (`small`, `reject` at four operators, `statements`, `statements-reject`) the same way, recorded by a ReleaseFast compiler of the same Zig sources (`tools/selfhost/receipts.py`). The default deep source has over 32,768 physical lines. The 128 KiB limit applies to command entry; `main` enters the pipeline through one real I/O task. Checker, fact sealing and lowering keep traversal turns on separate bounded-retention worklists. A large body can grow those worklists for its duration.
