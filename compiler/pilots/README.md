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

# Simplify graph replay

The graph replay starts at Simplify's decided terminators and edits. It recomputes layout (DFS order, predecessor counts, and join decisions), then runs the graph emitter. It does not repeat the analysis that decides the edits, build a graph index, or verify or lower the resulting graph. The Zig lane calls `Rebuild.layout` and `Rebuild.emit`. The Kova lane uses two owned sets of rows, dense value/block maps, and operand runs. Frozen node metadata is borrowed from the tape. `layout` measures just the read-only traversal over shared payloads; it does not stand in for a row-writing transformation.

From the repository root, choose a fresh `out`, compiler install and tape:

```sh
zig build -j3 -Doptimize=ReleaseFast -Dinternal-graph-kernel=true --prefix "$out/recorder"
KOVA_CACHE=0 KOVA_GRAPH_KERNEL_TAPE="$out/graph" \
  "$out/recorder/bin/kova" build --release --out-dir="$out/program" PACKAGE
zig build-exe -lc -O ReleaseFast -femit-bin="$out/zig-graph" \
  --dep graph_kernel -Mroot=compiler/pilots/graph_kernel.zig \
  -O ReleaseFast -Mgraph_kernel=src/graph_kernel.zig
"$out/recorder/bin/kova" build --release --out-dir="$out/native" compiler/pilots/graph_kernel.kova

"$out/zig-graph" "$out/graph" 32 > "$out/zig.out"
"$out/native/graph_kernel" "$out/graph" 32 > "$out/kova.out"
cmp "$out/graph.out" "$out/zig.out"
cmp "$out/graph.out" "$out/kova.out"
```

The recorder only observes successful rebuilds; an unchanged Simplify call leaves no row. Use a release build and disable caches so recompilation does not skip bodies. Recording is compiled out of normal builds, including Debug. It writes to exclusive paths and can decline to write after an I/O failure; require both fresh files. Neither tape is an interchange format or intended for untrusted input. The receipt compares emitted rows, types, slots, terminators, operands, bounds receipts, and layout. It omits the graph header and side data the emitter does not rewrite (for example input homes and ABI).

Both replays read the same tape, decode one body, repeat the chosen kernel on that body, and encode only the final result before advancing. Counters on the processes include startup, reading, decoding, reset, encoding, and writing. Only layout/rebuild/reset repeat, so use enough repetitions to amortize the rest. This is a replay of warm per-body work, not a whole compile. To price only layout append `layout` after the repetition count; compare these two stdout streams to one another separately from the full receipt.

## Calls-only transport

Set `KOVA_GRAPH_KERNEL_MODE=transport` on the same recording command. Use a fresh tape path. The recorder includes only callers that do not have entry transport and have both a transported and an ordinary direct call. It records the translated graphs and the callee lane plans, not a pre-expanded edit list. Lox (`bench/lox/kova`) and the front end (`bench/frontend/kova`) exercise this mode with real release bodies.

Both graph replayers detect the mode from the tape header; use the same commands without `layout`. Zig calls `Transport.rewrite`; Kova preserves value and block IDs and emits the lane loads, calls and result stores. Both write instruction, block and type rows and own the new argument runs. Untouched operands, terminator payloads, slots and bounds receipts remain with the decoded input. Check the whole receipt against the compiler's `.out` file before timing. The replay discards each rewrite before the next, not the input it borrows. It does not measure the residency of these rows across later compiler passes or rewrites of transported entries.

# MIR allocation replay

The recorded input is the projection of selected MIR read by register allocation: body and value numbering, block parameters, operand runs and pins, register banks, clobbers, reserved registers, exits and terminators, cheap constants and two-address constraints. Allocator-irrelevant MIR payloads do not travel. The immediate-width classification is recorded, not recomputed. The Zig lane reconstructs those fields in `Mir.Func` and calls `allocate.allocate` with its usual `Scratch` allocator. The Kova lane owns reusable dense columns, `u64` live-in and gen planes, and flat edit and slot runs. It does not use an arena. Both run the recorded fast or full mode, including the full-mode budget and retreat to fast. The receipt checks the ordered points, assigned operand registers, edits, slots, parameter homes, written register mask, outcome, loop alignment and CFG. Unused operand-register cells of an omitted instruction are not read. Frame layout, the allocation verifier, selection and native emission are outside this boundary.

From the repository root, with a fresh `out` and an absolute tape path:

```sh
zig build -j3 -Doptimize=ReleaseFast -Dinternal-mir-kernel=true --prefix "$out/recorder"
kova="$out/recorder/bin/kova"
export KOVA_CACHE=0 KOVA_INTERNAL_NO_STD_PREFIX_IMAGE=1 KOVA_INTERNAL_NO_STD_PACK=1
KOVA_INTERNAL_MIR_KERNEL="$out/trace" "$kova" build --release --out-dir="$out/program" PACKAGE
zig build-exe -lc -O ReleaseFast -femit-bin="$out/zig-mir" src/mir_replay.zig
"$kova" build --release --internal-symbols --out-dir="$out/native" compiler/pilots/mir_kernel

"$out/zig-mir" "$out/trace" 16 > "$out/zig.out"
"$out/native/mir_kernel" "$out/trace" 16 > "$out/kova.out"
cmp "$out/trace.out" "$out/zig.out"
cmp "$out/trace.out" "$out/kova.out"
```

Use `bench/lox/kova`, `bench/frontend/kova` and `bench/build_scale/gen.py`'s `write_package(path, 100000, 964)`. Capture each without `--release` as well for the fast path. Capture a large single body too: many small bodies do not test the high-water policy. Record on each target to exercise its own MIR and register environment. The recorder is absent from ordinary builds, including Debug. It writes `MIR2` and its receipt to exclusive paths; require both fresh, complete files. The tape is little-endian and trusted, not an interchange format.

Each process reads one tape, decodes one body, repeats the kernel and scratch reset on it, and encodes only its last plan before decoding the next body. Compare whole-process counters at equal counts; subtract a one-repeat control to estimate the extra kernel plus reset work without charging startup, decode and receipt handling to each repetition. Peak RSS is whole process, not a subtraction: it includes the tape and encoded receipts. On Linux use `perf stat -e instructions:u,cycles:u` and `bench/rusage_launch.c` or `/usr/bin/time` for RSS, with a child-only `PR_SET_THP_DISABLE` control on both binaries. On macOS `bench/rusage_launch.c` also reports instructions and cycles.

For the LLVM price, `python3 bench/mir_kernel_pgo.py "$out/llvm-build" --kova "$kova" --profdata /path/to/llvm-profdata --train FRONTEND_FAST FRONTEND_FULL` builds `llvm/mir_kernel` and `pgo/mir_kernel` under that directory. It trains on both frontend tapes, checks the training receipts, and uses the ordinary `core_llvm.py` build command for the timed links. The training image alone uses the profiler runtime. Use a matching Clang and `llvm-profdata`; the Linux training link also uses `ld.lld`, `objcopy` and Clang's profile archive. Compare each timed lane to the same receipt and include tapes not used for training.

## Recorder coexistence check

From the repository root, run this with Bash and a fresh absolute `out`. Check graph and MIR with and without compiled-in checker recording. Each combination must produce exactly its requested tapes and receipts.

```bash
(
  set -eu
  unset KOVA_GRAPH_KERNEL_TAPE KOVA_GRAPH_KERNEL_MODE KOVA_INTERNAL_MIR_KERNEL KOVA_INTERNAL_CHECKER_KERNEL
  export KOVA_CACHE=0 KOVA_INTERNAL_NO_STD_PREFIX_IMAGE=1 KOVA_INTERNAL_NO_STD_PACK=1
  for checker in false true; do
    prefix="$out/$checker"
    zig build -j3 -Dinternal-checker-kernel="$checker" -Dinternal-graph-kernel=true \
      -Dinternal-mir-kernel=true --prefix "$prefix"
    recorders=(KOVA_GRAPH_KERNEL_TAPE KOVA_INTERNAL_MIR_KERNEL)
    if [[ $checker == true ]]; then recorders+=(KOVA_INTERNAL_CHECKER_KERNEL); fi
    for ((mask = 0; mask < (1 << ${#recorders[@]}); mask++)); do
      dir="$prefix/tapes-$mask"
      mkdir "$dir"
      cmd=(env)
      for i in "${!recorders[@]}"; do
        if ((mask & (1 << i))); then cmd+=("${recorders[i]}=$dir/$i"); fi
      done
      "${cmd[@]}" "$prefix/bin/kova" build --release --out-dir="$dir/program" bench/lox/kova
      for i in "${!recorders[@]}"; do
        for file in "$dir/$i" "$dir/$i.out"; do
          if ((mask & (1 << i))); then test -s "$file"; else test ! -e "$file"; fi
        done
      done
    done
  done
)
```
