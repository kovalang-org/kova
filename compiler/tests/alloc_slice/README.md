# Allocation slice

The slice allocates the selected bodies recorded in `mir-I-N.ksm` selection fixtures and compares the port's allocation receipt with the recorded one, byte for byte. Each fixture's second run is the `MIR2` projection the existing compiler records at its allocator (instruction rows with allocation kinds, operands, block parameters, value banks, spare constants and the register environment); the third is its allocation receipt. The receipt covers the outcome (fast, full, or fast after full mode's live-word budget or a retreat), every instruction's edit spans, result and operand registers, the edits in order, spill slots, block parameter homes and, from full mode, loop depths, loop alignment and the control flow columns frame layout reads.

All bodies of all fixtures go through one `mir::Allocator`, as a compilation's bodies do, so the run also reports what the workspaces kept between bodies against their cap. A fixture that is not `KSM` v1 or has no allocation input is counted as skipped with its reason; any byte difference is reported with the first differing word, and fails the receipt.

From the repository root, with a host install built from this tree and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova tools/selfhost/seam_smoke.kova "$work/dev"
python3 -B tools/selfhost/seam_fixtures.py --release zig-out/bin/kova tools/selfhost/seam_smoke.kova "$work/release"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/alloc_slice
compiler/tests/alloc_slice/kova-out/release/alloc_slice receipt "$work"/*/one/mir-*.ksm
rm -r -- "$work"
```

A fixture records the image's first emitted body and the first with both a branch and a call. A program's generated entry often has both, so to record a large body, give `main` a `u8` result, which needs no error branch in the entry, and a call a release build keeps, such as one to a recursive function.
