# Emission slice

The slice selects, allocates and emits the post-optimisation graphs recorded in `mir-I-N.ksm` selection fixtures (`tools/selfhost/fixtures.md`) and compares each emitted fragment, encoded in the image wire, with the fragment the fixture recorded, byte for byte: code, read-only data, the PC table, symbols and fixups. Selection, allocation, frame layout, constant naming and encoding are all the port's; the fixture supplies the graph, the bindings' names, the entry shapes and the options. Every body's allocation goes through the allocation checker first.

Pass the witnesses for each image together. The receipt replays them by numeric emission ordinal into one output packet and one constant pool, then emits the pool once. By default it checks membership in the adjacent `fragments-I.kfr`. Unreproduced rows are listed by image, zero-based row and defined symbols. In the bounded `seam_smoke` captures only the generated C entry has a MIR witness: development rows 1 (Kova `main`) and 2 (`pick`), and release row 1 (Kova `main`), are skipped.

`--ordered-constants=N` requires complete fragment coverage and exactly `N` constants in every following image. The receipt compares their encoded rows in order, including names, alignment, bytes and fixups. `pooled_strings.kova` uses two distinct long literals in three bodies: the first is shared, and each has one alignment-one fragment with a trailing NUL, in first-use order. `controls.py EMIT_SLICE POOLED_STRINGS_ONE` checks that reversed argument order passes, but swapping or deleting a constant row or dropping the reuse witness fails.

A fixture names its target, so one build of the slice emits x86-64 Linux, arm64 Linux and macOS fixtures alike, whatever the host. `receipt` prints one line per fixture (with 16 bytes from the first difference, or the refusal's words), the selected operations the witnesses exercised and those none did, and the totals for body and image rows. `--require OP,...` fails if the witnesses did not emit each listed operation. `python3 tools/test.py fast` records its fixtures with the host's compiler, so its receipt covers the host's target only; `tools/selfhost/seam_corpus.py --host linux-arm64|macos` captures the seam corpus on the others, and the receipt reads their `*/one/mir-*.ksm` here. From the repository root, with a host install and its C reader archive:

```sh
work=$(mktemp -d)
python3 -B tools/selfhost/seam_fixtures.py zig-out/bin/kova tools/selfhost/seam_smoke.kova "$work/dev"
python3 -B tools/selfhost/seam_fixtures.py --release zig-out/bin/kova bench/set/kova "$work/release"
stash=$PWD/vendor/kstash/linux-x86_64  # the host's kstash archive
CC="cc -L$PWD/zig-out/lib -L$stash" CPATH="$PWD/zig-out/include:$stash" zig-out/bin/kova build --release compiler/tests/emit_slice
compiler/tests/emit_slice/kova-out/release/emit_slice receipt "$work"/*/one/mir-*.ksm
rm -r -- "$work"
```

By default, the recorder keeps an image's first emitted body, usually the generated entry, and the first with both a branch and a call. Use `--all-mir` with small inputs to capture bodies outside those two witnesses.

`programs/` holds inputs whose recorded bodies exercise the payloads the seam corpus reaches seldom: switch dispatch (`cov_switch`), float lanes and conversions (`cov_floats`), memory operands, record copies and byte-order reads (`cov_memory`), byte-order checks and swaps, in-place updates and inline zeroing (`cov_bytes`), integer widths, division and shifts (`cov_ints`), code addresses and indirect calls (`cov_calls`), constant tables past one and several BLAKE3 chunks (`cov_const`) and C records, callbacks and imported function values (`cov_c`, a package). Each `_r` file is the release variant, whose `main` (in `cov_bytes_r`, `work`) keeps a branch and a recursive call. Record each in a development build, and the `_r` files, `cov_ints`, `cov_const` and `cov_c` in a release build too, as above; for arm64, run the same commands there through `tools/remote_run.py --host linux-arm64|macos`, which builds the compiler at a commit on that host.

`far_branch.py DIR` writes `DIR/far_branch/far_branch.kova`, whose `far` holds a conditional branch over 1.5 MiB of code: past the ±1 MiB an arm64 `b.cond` or `cbz` reaches, so arm64 encodes the body again with each conditional branch as the inverted one over a `b`. Record it in a development build. A body past a `b`'s ±128 MiB, which arm64 refuses, has no witness: recording one takes a program of tens of millions of instructions.

The fast receipt uses `--all-mir` for `cov_c` (a C entry whose record is passed on the stack), `cov_select_hash` in release mode (an integer select and a hash seed read), and `cov_sanitize` with `--sanitize` (an exposed local and raw pointer loads and stores). It requires the corresponding `StackRecord`, `ScalarSelect`, `HashSeed`, `Lifetime` and `SanitizerAccess` operations. `Lifetime` counts exposed, unbounded homes with both live and dead markers in an address-sanitized body, not frame-only markers.
