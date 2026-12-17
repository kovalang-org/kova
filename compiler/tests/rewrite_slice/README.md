# Rewrite slice

The slice replays the optimiser's loop, branch and lane rewrites recorded in a capture's `graphs.tsv` and `graphs.rows` (`tools/core_graphs.md`): the `hoist-invariants`, `switches` and `select` stages and the late `unroll` stage, which runs as a body is emitted. A stage's input is the same body and variant's previous frame: the verified pre-opt graph, or the graph a later pass wrote. The Kova pass runs on it with the lane header's configuration; its output is verified as a pass's output with the body's recorded verifier inputs, and its graph rows must equal the stage's recorded frame byte for byte. A stage the recording left `unchanged` must be left unchanged.

A `skipped` stage, which the pipeline did not run, is not replayed but checked: the pass's own screen must refuse its input, and the screen must pass the input of every stage that ran. `select` is the exception the pipeline makes: it runs without its screen when the body's index survived the stage before: no edit since it was built, or any edit when the recording compiler verifies each pass's output (a Debug build, whose recording marks its `translated` stages `verified`). `unroll` has no skipped rows: without a candidate the stage is recorded `unchanged`.

`receipt [--dump DIR] CAPTURE...` prints one line per capture and the totals per stage of expected, matched (edited equal and unchanged), skipped by the screen and unmatched stages, and fails if one is unmatched. `--dump` writes a differing stage's rows to `DIR/ORDINAL.mine` and `DIR/ORDINAL.theirs`. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --release zig-out/bin/kova compiler/tests/rewrite_slice/input/rewrites.kova "$work/rewrites"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/rewrite_slice
compiler/tests/rewrite_slice/kova-out/release/rewrite_slice receipt "$work/rewrites/one"
rm -r -- "$work"
```
