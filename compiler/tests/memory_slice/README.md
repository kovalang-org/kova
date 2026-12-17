# Memory slice

The slice replays the optimiser's `forward-snapshots`, `path-leaves`, `memory` and `combine-loads` stages recorded in a capture's `graphs.tsv` and `graphs.rows` (`tools/core_graphs.md`). A stage's input is the same body and variant's previous frame: the verified pre-opt graph, or the graph a later pass wrote.

Before considering any pass, the receipt totals the pre-opt graph's slots with the optimiser's frame budget. Below that limit, the pass screen looks for a copy (or, with the lane's `memory_all`, any load) outside a sanitized body for `memory`, or a byte-run compare or two widened byte reads for `combine-loads`. Both snapshot passes require an interprocedural resolver, then a snapshot copy at the point where forwarding would run. Release alone does not imply a resolver: the demand route requires `inline` or `specialise`. With forwarding off, path leaves screens the input to inlining, or its own input if inlining is off too. Inlining can introduce copies that were already placed in the callee; those do not admit the caller. A `skipped` row must be one the screen rules out, and a row the pipeline ran must be one it lets through. The Kova pass's output is verified with the body's recorded verifier inputs, and its graph rows must equal the recorded frame byte for byte; `unchanged` must leave the graph unchanged. Only the `memory` stages that pass the screen are still counted as run and not ported.

The replay rebuilds call access summaries from the final body graph at each resolver `variant` row, including bodies not retained for splicing. It reads the result-home convention from the lane's `entry` frames; a `copy-created` row gives a specialised entry the convention of the callee it copies, but no access summary. During forwarding's discovery scan the replay requires the same sequence of direct resolver requests as the tape and advances visibility to the corresponding `resolved` row only when the pass makes a request. Path leaves uses the summaries visible at its own stage, without requesting new bodies.

`receipt [--dump DIR] [--show-skips] CAPTURE...` prints per capture and stage, then in total: rows checked (all but runs with no port), matched (edited equal or unchanged), skipped by reason, run and not ported, and unmatched. `--show-skips` reports each checked skip by lane and ordinal. The receipt also counts forwarded and placed snapshots, moved copies and lane reads, and what `combine-loads` combined. Any unmatched row fails the receipt. `--dump` writes a differing stage's rows to `DIR/ORDINAL.mine` and `DIR/ORDINAL.theirs`. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --release zig-out/bin/kova bench/byte_hash/kova "$work/byte_hash"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/memory_slice
compiler/tests/memory_slice/kova-out/release/memory_slice receipt "$work/byte_hash/one"
rm -r -- "$work"
```

`python3 -B compiler/tests/memory_slice/controls.py DRIVER CAPTURE OUT` checks two refusals against a release capture such as `loc`: changing an upstream `simplify` from `edited` to `skipped` without touching its frame, and deleting that body's pre-opt TSV row. `OUT` must be new. Both mutations leave `graphs.rows` intact.
