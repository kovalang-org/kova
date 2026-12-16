# Emission slice

The slice selects, allocates and emits the post-optimisation graphs recorded in `mir-I-N.ksm` selection fixtures (`tools/selfhost/fixtures.md`) and compares each emitted fragment, encoded in the image wire, with the fragment the fixture recorded, byte for byte: code, read-only data, the PC table, symbols and fixups. Selection, allocation, frame layout, constant naming and encoding are all the port's; the fixture supplies the graph, the bindings' names, the entry shapes and the options. Every body's allocation goes through the allocation checker first.

It then reads the image's ordered fragments beside the fixture (`fragments-I.kfr`) and looks for each fragment it produced there: the witness and the constant objects it named. The other rows have no recorded graph in a selection fixture, which holds two witnesses per image, so they count as skipped.

A fixture names its target, so one build of the slice emits x86-64 Linux, arm64 Linux and macOS fixtures alike, whatever the host. `receipt` prints one line per fixture (an unmatched one with 16 bytes of each fragment where they first differ, a refused one with the refusal's words), then the selected operations the witnesses exercised and those none did, then the counts of expected, matched, skipped and unmatched bodies and image rows. `python3 tools/test.py fast` records its fixtures with the host's compiler, so its receipt covers the host's target only; `tools/selfhost/seam_corpus.py --host linux-arm64|macos` captures the seam corpus on the others, and the receipt reads their `*/one/mir-*.ksm` here. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova tools/selfhost/seam_smoke.kova "$work/dev"
python3 -B tools/selfhost/seam_fixtures.py --release zig-out/bin/kova bench/set/kova "$work/release"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/emit_slice
compiler/tests/emit_slice/kova-out/release/emit_slice receipt "$work"/*/one/mir-*.ksm
rm -r -- "$work"
```

A fixture records an image's first emitted body, usually the generated entry, and the first with both a branch and a call. To record a chosen body in a development build, give `main` no branch and have it call that body; in a release build, where calls are inlined, give `main` a branch and a call the optimiser keeps, such as one to a recursive function.

`programs/` holds inputs whose recorded bodies exercise the payloads the seam corpus reaches seldom: switch dispatch (`cov_switch`), float lanes and conversions (`cov_floats`), memory operands, record copies and byte-order reads (`cov_memory`), byte-order checks and swaps, in-place updates and inline zeroing (`cov_bytes`), integer widths, division and shifts (`cov_ints`), code addresses and indirect calls (`cov_calls`), constant tables past one and several BLAKE3 chunks (`cov_const`) and C records, callbacks and imported function values (`cov_c`, a package). Each `_r` file is the release variant, whose `main` (in `cov_bytes_r`, `work`) keeps a branch and a recursive call. Record each in a development build, and the `_r` files, `cov_ints`, `cov_const` and `cov_c` in a release build too, as above; for arm64, run the same commands there through `tools/remote_run.py --host linux-arm64|macos`, which builds the compiler at a commit on that host.

`far_branch.py DIR` writes `DIR/far_branch/far_branch.kova`, whose `far` holds a conditional branch over 1.5 MiB of code: past the ±1 MiB an arm64 `b.cond` or `cbz` reaches, so arm64 encodes the body again with each conditional branch as the inverted one over a `b`. Record it in a development build. A body past a `b`'s ±128 MiB, which arm64 refuses, has no witness: recording one takes a program of tens of millions of instructions.

No program here reaches a C entry's record on the stack (`StackRecord`), an integer select (`ScalarSelect`), the hash seed read (`HashSeed`) or a sanitizer's access check (`SanitizerAccess`) in a recorded body: a fixture records only an image's first body and its first with a branch and a call, and `seam_fixtures.py` records no sanitized build.
