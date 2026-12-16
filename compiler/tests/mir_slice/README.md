# Selection slice

The slice runs the Kova instruction selector on the post-optimisation graphs recorded in `mir-I-N.ksm` selection fixtures (`tools/selfhost/fixtures.md`). It compares the `MIR2` allocation input it encodes with the recorded words, byte for byte. Those words carry each block's parameters, whether each value is a float, the spare constants, the operands with their pins, and the selected instructions in block order: each one's block, allocation class, operand run, result, branch and switch targets and clobbers. All of them are the port's own results. An instruction's other payloads (its operation kind, immediates, memory operands, record parts) and the lanes' widths are not in these words; the emitted fragment is where they show. Its inputs come from the fixture: the graph rows, the ABI bindings and entry shapes (logical and emitted lanes), the target and the selection options. Nothing comes from the recorded `MIR2` beyond the compared bytes.

`receipt` prints one line per fixture, then the counts of expected, matched and unmatched fixtures, and fails if one is unmatched. A fixture names its target, so one build of the slice reads x86-64 Linux, arm64 Linux and macOS captures alike; arm64's wide literals inside loops are hoisted by the MIR loop depths of allocation's liveness, which the selector computes itself. `python3 tools/test.py fast` records its fixtures with the host's compiler, so its receipt covers the host's target only; `tools/selfhost/seam_corpus.py --host linux-arm64|macos` captures the others, and the receipt reads their `*/one/mir-*.ksm` here. `--out DIR` writes each fixture's selected words to `DIR/N.mir2`, where `N` is the argument's position. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova bench/set/kova "$work/set"
python3 -B tools/selfhost/seam_fixtures.py --release zig-out/bin/kova bench/set/kova "$work/set-release"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/mir_slice
compiler/tests/mir_slice/kova-out/release/mir_slice receipt "$work"/*/one/mir-*.ksm
rm -r -- "$work"
```
