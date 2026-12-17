# Inline slice

The slice replays what a release build records about retained variants and splices (`tools/core_graphs.md`, `tools/selfhost/fixtures.md` "Neutral rows"): the `variant`, `resolve`, `resolved` and `inline-admission` rows of a capture's `graphs.tsv`, and its `inline` and `specialise` stages with their frames in `graphs.rows`.

- A `variant` row follows its body's last stage. The Kova store keeps that graph, or not, as the build did: out of line when the capture's `--out-of-line` list (from `core-0.ksc`) names the body, else by size, slot bytes, shape and budget. Its kind, number, callee, size and the store's units, called-once units and refusals must equal the recorded row's. The store's byte count is not compared: it measures the existing compiler's own memory layout, which the budget does not read.
- An `inline` or `specialise` stage runs the Kova pass on its input. Its resolver answers from the `resolve` and `resolved` rows its caller asked, in their order: the pass must ask exactly those, with the same called-once flag, and its admission decisions (`candidate`, `arguments`, `placement`, `admitted`, `budget`, with prices and the budget left) must equal the recorded rows one for one. Its output is verified as a pass's output and must equal the recorded frame byte for byte, or the input must stay unchanged where the recording left it.

A recording holds no code parameters, iterator marks or plan keys of closures and continuations, so the replay serves programs without them: a `copy-*` row, a caller that is no plan entry, a splice whose call names a prototype row of the callee's frame, or a leading-guard variant is unmatched, as is a recorded resolution or admission no replayed stage made.

`receipt CAPTURE...` prints a line per capture and the totals, and fails if a row is unmatched. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B compiler/tests/inline_slice/generate.py . "$work/in"
python3 -B tools/selfhost/seam_fixtures.py --release --budget zig-out/bin/kova "$work/in/budget/budget.kova" "$work/budget"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/inline_slice
compiler/tests/inline_slice/kova-out/release/inline_slice receipt "$work/budget/one"
rm -r -- "$work"
```
