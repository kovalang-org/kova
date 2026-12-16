# Simplify slice

The slice replays the optimiser's `simplify` and `simplify-after-promote` stages recorded in a capture's `graphs.tsv` and `graphs.rows` (`tools/core_graphs.md`). A stage's input is the same body and variant's previous frame: the verified pre-opt graph, or the graph a later pass wrote. The Kova pass runs on it with the lane header's simplify rules; its output is verified as a pass's output with the body's recorded verifier inputs, and its graph rows must equal the stage's recorded frame byte for byte. A stage the recording left `unchanged` must be left unchanged; a `skipped` one, which the pipeline did not run, is counted and not replayed.

`receipt [--dump DIR] CAPTURE...` prints one line per capture and the totals of expected, matched, skipped and unmatched stages, and fails if one is unmatched. `--dump` writes a differing stage's rows to `DIR/ORDINAL.mine` and `DIR/ORDINAL.theirs`. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --release zig-out/bin/kova tests/cases/programs/wordfreq "$work/wordfreq"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/simplify_slice
compiler/tests/simplify_slice/kova-out/release/simplify_slice receipt "$work/wordfreq/one"
rm -r -- "$work"
```

Development captures record `simplify-after-promote` only where operators are spliced; the pass then also merges the address calculations and conversions the splices repeat.
