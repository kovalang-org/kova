# Rewrite slice

The slice replays the optimiser's loop, branch and lane rewrites recorded in a capture's `graphs.tsv` and `graphs.rows` (`tools/core_graphs.md`): `promote`, `promote-after-inline`, `hoist-invariants`, `switches`, `select`, `lookup-table` and late `unroll`, which runs as a body is emitted. A stage's input is the same body and variant's previous frame: the verified pre-opt graph, or the graph a later pass wrote. The Kova pass runs on it with the lane header's configuration; its output is verified as a pass's output with the body's recorded verifier inputs, and its graph rows must equal the stage's recorded frame byte for byte. A stage the recording left `unchanged` must be left unchanged.

The driver decides whether to run a pass before comparing its recorded status. The pre-opt frame-size limit applies to the whole pipeline. `select` starts with the pre-opt index: a run without an edit keeps or builds the index, a skip leaves it alone, and a graph replacement keeps it only when the recorder verifies every edit. The receipt reads that rule from each lane's `translated` rows and assumes ReleaseFast if the lane has no such row. For upstream passes not replayed here, an empty `unchanged` frame shows that the pass ran. Late `unroll` is outside the pipeline and has no skipped status. These checks require a graph input and empty frames for `unchanged` and `skipped`.

Second promotion uses the recorded `inline` and `memory` graph replacements of the same body. Its replay and its no-edit skips are conditional coverage, not independent checks of what inlining or memory would have done.

Promotion reads the checked image (`core-N.ksc` for lane `N`) to distinguish a slice's descriptor from other two-word storage. The same image supplies scalar array strides if an intermediate rewrite moves a receipt onto an array before a later pass removes it: the pre-opt verifier need not have read that array. `input/promotion_tie.kova` asserts that `a`–`g` take the seven new loop-header parameters and `h` and `j` remain in memory.

Lookup-table replay joins the demand record's typed target to Plan entries and specialised copies. The Plan entry and logical prototype determine whether the result uses a hidden home; an ordinary pointer return does not. `input/lookup.kova` requires scalar, transported multi-lane and hidden-home table rewrites.

`receipt [--dump DIR] [--witnesses] CAPTURE...` reports checked, matched, skipped, conditional and unmatched rows, and fails if any are unmatched. `--witnesses` requires the promotion-tie and lookup captures first and checks their specific rewrites. `--dump` writes a differing stage's rows to `DIR/ORDINAL.mine` and `DIR/ORDINAL.theirs`. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py --release zig-out/bin/kova compiler/tests/rewrite_slice/input/rewrites.kova "$work/rewrites"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/rewrite_slice
compiler/tests/rewrite_slice/kova-out/release/rewrite_slice receipt "$work/rewrites/one"
rm -r -- "$work"
```
