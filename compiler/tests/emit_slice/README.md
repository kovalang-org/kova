# Emission slice

The slice selects, allocates and emits the post-optimisation graphs recorded in `mir-I-N.ksm` selection fixtures (`tools/selfhost/fixtures.md`) and compares each emitted fragment, encoded in the image wire, with the fragment the fixture recorded, byte for byte: code, read-only data, the PC table, symbols and fixups. Selection, allocation, frame layout, constant naming and encoding are all the port's; the fixture supplies the graph, the bindings' names, the entry shapes and the options. Every body's allocation goes through the allocation checker first.

It then reads the image's ordered fragments beside the fixture (`fragments-I.kfr`) and looks for each fragment it produced there: the witness and the constant objects it named. The other rows have no recorded graph in a selection fixture, which holds two witnesses per image, so they count as skipped.

`receipt` prints one line per fixture, then the selected operations the witnesses exercised and those none did, then the counts of expected, matched, skipped and unmatched bodies and image rows. Arm64 fixtures are skipped: arm64 selection is not ported. From the repository root, with a host install and its C reader archive:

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

`programs/` holds inputs whose recorded bodies exercise the payloads the seam corpus reaches seldom: switch dispatch (`cov_switch`), float lanes and conversions (`cov_floats`), memory operands, record copies and byte-order reads (`cov_memory`), byte-order checks and swaps, in-place updates and inline zeroing (`cov_bytes`), integer widths, division and shifts (`cov_ints`), code addresses and indirect calls (`cov_calls`), constant tables past one and several BLAKE3 chunks (`cov_const`) and C records, callbacks and imported function values (`cov_c`, a package). Each `_r` file is the release variant, whose `main` (in `cov_bytes_r`, `work`) keeps a branch and a recursive call. Record each in a development build, and the `_r` files, `cov_ints`, `cov_const` and `cov_c` in a release build too, as above.

No program here reaches a C entry's record on the stack (`StackRecord`), an integer select (`ScalarSelect`), the hash seed read (`HashSeed`) or a sanitizer's access check (`SanitizerAccess`) in a recorded body: a fixture records only an image's first body and its first with a branch and a call, and `seam_fixtures.py` records no sanitized build.
