# Simplify slice

The slice replays the optimiser's `simplify` and `simplify-after-promote` stages recorded in a capture's `graphs.tsv` and `graphs.rows` (`tools/core_graphs.md`). A stage's input is the same body and variant's previous frame: the verified pre-opt graph, or the graph a later pass wrote. The Kova pass runs on it with the lane header's simplify rules; its output is verified as a pass's output with the body's recorded verifier inputs, and its graph rows must equal the stage's recorded frame byte for byte. The slice decides whether to run before comparing the expected status. The frame limit is checked on the pre-opt graph. For a body within that limit, the cleanup runs only if `promote`, `inline`, or `memory` produced a nonempty edit frame for that same body and variant. These cleanup results, including checked skips, are conditional on the recorded upstream edits, not on replaying those passes. Both `unchanged` and `skipped` must have empty frames.

`receipt [--dump DIR] CAPTURE...` prints one line per capture and the totals of expected, matched, checked skips, conditional and unmatched stages, and fails if one is unmatched. `--dump` writes a differing stage's rows to `DIR/ORDINAL.mine` and `DIR/ORDINAL.theirs`. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --release zig-out/bin/kova tests/cases/programs/wordfreq "$work/wordfreq"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/simplify_slice
driver=compiler/tests/simplify_slice/kova-out/release/simplify_slice
"$driver" receipt "$work/wordfreq/one"
python3 -B compiler/tests/simplify_slice/controls.py "$driver" "$work/wordfreq/one" "$work/invalid"
rm -r -- "$work"
```

Development captures record `simplify-after-promote` only where operators are spliced; the pass then also merges the address calculations and conversions the splices repeat.
