# Checker storage replay

The replay prices lookup and publication, not type resolution or a whole check. It takes the package's symbol index and its source-built library prefix, written file scope lookups, and type interning probes, insertions, and serial body publication from the compiler. The Zig replay calls `Table.find`, `FileScope.lookup`, `Overlay`, and the row and interning transfer in `Job.publish`. The Kova replay uses ordered lists, a hash-to-candidate index with exact comparison, and flat rows. It scans only written import bindings, preserving the smallest import ordinal on a match. It hashes borrowed probe bytes and copies a newly interned key once into a compilation-owned byte pool. Publication transfers the key's span, not its bytes.

From the repository root, with a fresh output directory (`out` below). The recorder is compiled out of ordinary builds. Use a separate install with the internal build option to collect a tape:

```sh
zig build -Doptimize=ReleaseFast -Dinternal-checker-kernel=true --prefix "$out/recorder"
export KOVA_CACHE=0
KOVA_INTERNAL_NO_STD_PREFIX_IMAGE=1 KOVA_INTERNAL_NO_STD_PACK=1 \
  KOVA_INTERNAL_CHECKER_KERNEL="$out/trace" "$out/recorder/bin/kova" build --out-dir="$out/program" PACKAGE

zig build-exe -lc -O ReleaseFast -femit-bin="$out/zig-replay" \
  --dep checker -Mroot=compiler/pilots/checker_kernel.zig \
  -O ReleaseFast --dep aro --dep aro_headers -Mchecker=src/checker.zig \
  --dep build_options --dep system_defaults -Maro=vendor/aro/aro.zig \
  -Maro_headers=vendor/aro/builtin_headers.zig \
  -Mbuild_options=vendor/aro/build_options.zig -Msystem_defaults=vendor/aro/system_defaults.zig
"$out/recorder/bin/kova" build --release --out-dir="$out/native" compiler/pilots/checker_kernel.kova

"$out/zig-replay" "$out/trace" > "$out/zig.out"
"$out/native/checker_kernel" "$out/trace" > "$out/kova.out"
cmp "$out/trace.out" "$out/zig.out"
cmp "$out/trace.out" "$out/kova.out"
```

Both replays take an optional repetition count. They load the trace once, replay from empty state each time, and write the last result. Counters on the processes include fixture decoding, table construction, receipt encoding and cleanup. They do not include compiling the input package. Use repeat counts large enough that startup and the final write are immaterial, and compare both binaries on the same file.

`KCKERN01` is an internal recording, not an interchange format. Words are little-endian; a byte run is its length followed by its bytes and zero padding to eight bytes. `kernel_trace.zig` writes the stream and the expected results from completed operations; replay stdout is those results in encounter order. The recorder can silently decline a run or leave an incomplete pair on I/O failure. Use fresh paths and require both files and a complete replay. It never decodes a lazy installed row, changes what is checked, or overwrites an existing file.

Coverage is deliberately narrow: the frozen prefix is source-built, the traced scopes are written package files, and interning covers package state and ordinary serial body jobs. The row comparison covers ordinals, edits, spelling and arguments, not the meaning of other type payloads. Local-flow lookup, attached lookup, cache replay, speculative jobs and publication of non-type journals are outside this loop.
