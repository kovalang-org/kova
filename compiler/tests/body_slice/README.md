# Deferred-body slice

The slice checks one ordinary private body containing scalar wrapping arithmetic, a branch, an empty record held for its cleanup, and a scalar return. The success and rejection inputs have the same function span. The rejection changes the last operand to a misspelled constant after the body has staged the scoped owner and checked the inner spine. It checks that the erred body is published with its partial work (its locals and the error expression), without facts, and that lowering skips it; the next job then uses the same compilation and lowering workspaces.

Inputs come from the existing compiler's recorded seams, not from the source text: `front-0.ksf` gives the source snapshot, `front-0.ksd` the file scopes, local signatures and type names, and `core-0.ksc` (accepted checks only) the image's prefix sizes and planning options. The driver joins the named function's recorded signature to its declaration by the name's offset. The entry's lanes are the signature's scalar lanes and the caller's site pointer; the graph's check, copy and trace settings come from the recorded options; the cleanup runner and drop step are Plan's bindings, read from the recorded `graphs.tsv`.

`walk` only checks, seals and lowers. `receipt` also compares, byte for byte:

- the diagnostics and edits with `front-0.tsv`, in its row format;
- the accepted body's checked-image function row (declaration fields, locals, inline statements, then every expression, location, the fact packet and its template as objects) with the row of `core-0.ksc` that has the same body key, matching object references as a bijection between the two numberings;
- the verified graph with its pre-optimisation frame in `graphs.rows`, with the frame's ABI prototypes taken from the recording (Plan's output).

Some compared bytes are not the port's own results. The function's image slot is the matched row's position after the prefix functions. The row writer spells the declaration's identity and the hidden local's name by the existing compiler's rules, and writes the fields this slice does not model as this body has them: declaration and local flags, and expression intents. The ABI prototypes come from the recording. A wrong rule or constant still shows as a difference, but agreement there checks the writer, not the checker. A port that computes one of these fields writes its own value.

It names the rows it skipped (the file's other bodies) and any recorded row it could not match. A rejected body is published erred, without facts, and not lowered; its checked rows have no recording, since a refused check writes no image. Set `KOVA_SLICE_FRAME=PATH` to write a differing graph frame for inspection. From the repository root, with a host install built from this tree and its C reader archive:

```sh
work=$(mktemp -d)
python3 compiler/tests/body_slice/generate.py "$work/in"
for leaf in small accept; do
    python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova "$work/in/$leaf/branch.kova" "$work/$leaf"
done
python3 -B tools/selfhost/seam_fixtures.py --invalid zig-out/bin/kova "$work/in/reject/branch.kova" "$work/reject"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/body_slice
probe=$PWD/compiler/tests/body_slice/kova-out/release/body_slice
(ulimit -s 128; "$probe" receipt walk "$work/small/one" "$work/reject/one" "$work/accept/one")
rm -r -- "$work"
```

The default deep source has over 32,768 physical lines. The 128 KiB limit applies to command entry; `main` enters the pipeline through one real I/O task. Checker, fact sealing and lowering keep traversal turns on separate bounded-retention worklists. A large body can grow those worklists for its duration.

