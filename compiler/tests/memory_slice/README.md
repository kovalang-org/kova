# Memory slice

The slice replays the optimiser's `forward-snapshots`, `path-leaves`, `memory` and `combine-loads` stages recorded in a capture's `graphs.tsv` and `graphs.rows` (`tools/core_graphs.md`). A stage's input is the same body and variant's previous frame: the verified pre-opt graph, or the graph a later pass wrote.

Every stage first goes through Kova's port of the pipeline's applicability screen for its pass: a copy (or, with the lane's `memory_all`, any load) outside a sanitized body for `memory`; a byte-run compare or two widened byte reads for `combine-loads`; a snapshot copy in the graph snapshot forwarding receives for both snapshot passes. A stage the recording marks `skipped` must be one the screen rules out, and a stage the pipeline ran must be one it lets through; either disagreement is unmatched. A stage that passes the screen is replayed when its pass is ported: the Kova pass's output is verified as a pass's output with the body's recorded verifier inputs, and its graph rows must equal the stage's recorded frame byte for byte; a stage the recording left `unchanged` must be left unchanged. `combine-loads` and `forward-snapshots` are ported; stages of `memory` and `path-leaves` that pass the screen are counted as run and not ported.

The snapshot pass rebuilds call access summaries from the final body graph at each resolver `variant` row, including bodies not retained for splicing. It reads the result-home convention from the lane's `entry` frames. During the pass's discovery scan the replay requires the same sequence of direct resolver requests as the tape and advances visibility to the corresponding `resolved` row only when the pass makes a request. A callee built during the scan is not visible to earlier calls.

`receipt [--dump DIR] CAPTURE...` prints, per capture and stage, the rows that are edited and equal, unchanged as recorded, skipped as screened, run and not ported, and unmatched, then the totals, snapshots forwarded and what `combine-loads` combined, and fails if one is unmatched. `--dump` writes a differing stage's rows to `DIR/ORDINAL.mine` and `DIR/ORDINAL.theirs`. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --release zig-out/bin/kova bench/byte_hash/kova "$work/byte_hash"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/memory_slice
compiler/tests/memory_slice/kova-out/release/memory_slice receipt "$work/byte_hash/one"
rm -r -- "$work"
```

The passes run only in release builds: a development capture records none of these stages.
