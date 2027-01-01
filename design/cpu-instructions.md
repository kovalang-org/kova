# Optional CPU instructions

Part of the [design brief](README.md). Related: [SIMD vectors](expressions.md#simd-vectors), [builds](build.md#build-modes-and-checks), [effects](effects.md), [complete CRC-32 example](cpu-crc32.md).

## Decisions

### Check calls to marked functions

A checksum may run millions of steps. We want one check before them and none inside.

- **A: check the call (chosen)** — `if arm64::has_crc32() { return fast(xs) }`, with `#cpu(arm64::crc32)` on `fast`. The loop can use the instruction directly. Needs one rule for calls.
- **B: always callable** — `crc = bits::crc32_u64(crc, word)`. No syntax or missed checks. Needs a software version of every operation and may check every word.
- **C: pair two functions** — `#fallback(slow)` on `fast`, then `fast(xs)` anywhere. No guard to forget, but the call hides the choice and every helper needs a fallback or a checked-call rule too.

Why A: a slow CRC loop uses a table, not software imitations of individual multiplies. The caller knows when the input is long enough. [Worked example](cpu-crc32.md).

### Name the processor unless the bits are portable

On x86 the CRC32 instruction computes CRC-32C. On ARM, CRC32 and CRC32C are different instructions.

- **A: name the processor (chosen)** — `arm64::crc32_u64(c, w)` vs `x86_64::crc32c_u64(c, w)`. Matches instruction manuals without copying their ambiguity. Two spellings where results do agree.
- **B: name only the calculation** — `bits::crc32c_u64(c, w)`. Share more source, but a common AES round or byte shuffle may require extra work and a new definition of the operation.

Why A: Go separates hardware operations too. Keep one portable name where Kova already defines the bits, e.g. `math::count_ones(w)`.

## What a program writes

Available now: `arm64::crc32` and `x86_64::sse42` for CRC, `x86_64::pclmul` with four carryless products and `x86_64::popcnt` with [`math::count_ones`](../docs/simd-vectors.md#cpu-instructions). The other operations and their examples below describe the extensions.

Reverse each 16-byte record. This example shows the choice, not a speed claim for one record.

```kova
import std::cpu::x86_64

fn reverse_record(src: [16]u8) u8x16 {
    if x86_64::has_ssse3() {
        return reverse_fast(src)
    }
    var out = [16]u8.filled(0)
    for i in 0..<16 {
        out[i] = src[15 - i]
    }
    return u8x16.load(out)
}

#cpu(x86_64::ssse3)
fn reverse_fast(src: [16]u8) u8x16 {
    let order = u8x16.load([15, 14, 13, 12, 11, 10, 9, 8, 7, 6, 5, 4, 3, 2, 1, 0])
    return x86_64::shuffle_bytes(u8x16.load(src), order)
}
```

For many records put the loop **inside** `reverse_fast` and the other loop after the test. Checking once per buffer costs a cached load, a bit test and a branch, not a processor query per record. A permanently selected function pointer would still cost an indirect call, need initialization on entry from C and make a length cutoff harder to see. No claim that a branch is always cheaper.

### What the checker accepts

- A mark on a named, free Kova function lists one processor's features, e.g. `#cpu(x86_64::aes, x86_64::pclmul)`. Each name resolves through the imported module, not by text. A feature name is only valid in a mark; its query is `has_` followed by that name. Reject unknown, repeated or mixed-processor entries. Show the mark in the signature, including across packages and in generated documentation. No user-defined features.
- A function starts with just its declared features and their documented implications. A direct call needs all the callee's features. The **then block** of exactly `if module::has_feature()` adds that feature for direct calls, including in nested blocks. Nest tests to add more. Nothing flows out or into `else`. Reject incompatible nested grants. No reasoning about a stored boolean, `&&`, negation, a previous return or a user function with the same name. The query itself returns an ordinary `bool`.
- **Instructions require the mark**, not just the test. A test permits entry into a stronger function; it does not change the instructions allowed in its own function. This keeps a multiply that looks safe to move out of a loop from moving above the test. A marked function can call an equally or less demanding helper without testing again. No bypass through unchecked release builds, raw pointers or a high build minimum.
- No marked function or instruction as a value, even inside the guard. A `pub fn` can carry a requirement across Kova modules. No marked method, operator, interface implementation, C entry, C export or direct `spawn` target. Pass, export or spawn an ordinary wrapper that tests and chooses. A new anonymous function starts with no grants even if immediately called. Generic bodies use their own signatures, never a caller's features or a particular type argument's implementation. No changes to function types or interface tables.
- A guard is not proof that two algorithms agree. Keep tests for wrong results and wrong lengths. Test helpers in particular must not acquire a way to promise hardware they lack.

Expected first attempts, from C and Rust habits rather than a writing trial: call the instruction directly under `if`, save the test as `let ok`, or save the fast function for later. Point at the failing use:

```text
reverse_fast needs x86_64::ssse3. Call it inside `if x86_64::has_ssse3() { ... }`,
with nothing else in the test, or mark the caller `#cpu(x86_64::ssse3)`.
A saved result or an earlier `return` does not count.

x86_64::shuffle_bytes needs a function marked `#cpu(x86_64::ssse3)`.
Move the operation into a marked helper and call it inside `if x86_64::has_ssse3() { ... }`.

reverse_fast needs x86_64::ssse3, so it can only be called directly,
not passed, stored or spawned. Pass `reverse_record` instead,
with the CPU test inside it.
```

The last example assumes `reverse_record` is the intended wrapper; when unknown, say “pass an unmarked function that tests `x86_64::has_ssse3()` and calls `reverse_fast` instead.” List only missing features. Name the exact guard for an unknown spelling when unambiguous. Do not insert a fallback or propagate a new requirement automatically.

## One source, three builds

Both modules and their signatures exist on every target. In the [CRC example](cpu-crc32.md), ARM tests `crc32`, x86 tests `pclmul` only for at least 16 bytes and a web page uses the table alone. Check **all** bodies, imports and calls first, so a typo isn't hidden until a cross-build. Before collecting code to emit, even in development, fold foreign queries to false and omit their then blocks and foreign marked bodies. No foreign symbols, instructions, detection code or traps in wasm. A marked function is never a root. An ordinary helper mentioned only there need not be emitted. This doesn't hide a platform-only import: use the existing [target file rules](modules.md) for those.

The checker's proof is local: the only way into a marked body is a direct call, its requirements are covered by the caller's mark plus enclosing positive tests, and an unmarked entry starts empty. In generated code keep the baseline calling convention. Inline only when the receiving **function's** features cover the callee's, not on the strength of an enclosing test. Preserve the call's control dependence: no speculation, outlining to a weaker function or hoisting across the guard, even for a pure call. Check selected instructions against their enclosing function. Never silently expand a missing encoding to a baseline call per operation.

### What a yes promises

Platform assumption: CPU features visible to a process are the same on every CPU it can run on and do not shrink during its lifetime, including after a VM migration. The existing CRC and cryptography dispatch in `std` and runtime tests in other languages rely on this too. On such a platform a program that compiles cannot execute a marked instruction the CPU lacks. This is a property of the platform, not something the program must check.

- `has_*()` means usable by the process for its lifetime, not “the core I happen to be on reported a bit”. Like a target constant, no `std::Io` or task-pool `std::Cpu` required. This deliberately makes a machine property observable in computation; it is not a clock, a core ID or a poll. Don't use it to select a file format. Simulated runs can force the baseline too.
- Cache an immutable mask on first demand in baseline code, shared by threads of the linked image. Use existing once/atomic support, including entry through a C library before any Kova main. Separate linked copies may each initialize. No constructor or implicit initialization for non-users. Check CPU **and** OS support. For POPCNT use x86 CPUID. For features with extra register state (such as AVX), the detector must also check OS support for saving it. Use OS process capabilities where available, e.g. Linux/Android arm64 `AT_HWCAP`. Never pin a task or probe by faulting. A suspended marked frame may resume on another worker.
- Development uses the baseline plus guarded functions. The planned root release [`min_cpu`](build.md#build-modes-and-checks) adds a guaranteed floor to every emitted function, not to source permissions. Fold covered queries to true and drop unreachable alternatives; leave unrelated checks intact. x86-64 v3 covers SSSE3 and POPCNT, **not** PCLMUL, AES or SHA. A fixed-floor binary still requires that machine; dependencies cannot raise the floor. Include floor, target, feature requirements and operation-table version in affected reuse keys. Never detect the build host to select code.
- `KOVA_CPU_BASELINE=1` masks off optional features for a fresh process, including dependencies. CRC32 is part of the target on Apple silicon Macs and supported iOS devices, so its test folds to true even under this setting. On Linux and Android arm64 the test reads `HWCAP_CRC32`, on Windows arm64 `IsProcessorFeaturePresent`, and on x86-64 CRC-32C uses the SSE4.2 bit of CPUID. Only the exact value `1` counts; anything else is as if unset. The process reads it once, at the first test, so a library obeys the environment of the program that loaded it. `kova test` neither uses nor saves results under this switch. It can never force a feature on. A future raised floor must not pretend this switch undoes emitted instructions. Compare both paths on capable machines in development and release, checks on and off; also run on a masked VM or old CPU to catch leaked instructions. A mask alone cannot catch them.

## Operations and their limits

The CRC instructions on both processors and x86-64 POPCNT and PCLMUL are built. The rest are planned families, not a promise to expose an entire instruction set. Use existing scalar and 128-bit vector types. Add one family at a time with examples and reference answers.

| Processor and feature | Names and meaning |
|---|---|
| `arm64::crc32` | `crc32_u8`, `crc32_u64`, `crc32c_u8`, `crc32c_u64`: `(u32, word) u32`, IEEE or Castagnoli, reflected, low byte first, no complement |
| `x86_64::sse42` | `crc32c_u8`, `crc32c_u64` only; no misleading `crc32` alias |
| `x86_64::pclmul`, `arm64::pmull` | `clmul_ll`, `clmul_hh` on both; also `clmul_lh`, `clmul_hl` on x86. `(u64x2, u64x2) u64x2`, select low/high lane of left then right, multiply without carries, low half first |
| `x86_64::ssse3`, arm64 baseline | `shuffle_bytes(data, indices)` on `u8x16` (PSHUFB: high bit zeros, otherwise low nibble selects); ARM `lookup_bytes` (TBL: all indices ≥16 zero). Baseline operations need no mark |
| `x86_64::aes`, `arm64::aes` | `aesenc`, `aesenclast`, `aesdec`, `aesdeclast` vs `aese`, `aesd`, `aesmc`, `aesimc` on `u8x16`. x86 mixes before the round-key XOR; ARM separates mixing and adds the key before substitution. Not interchangeable |
| `x86_64::sha`, `arm64::sha2` | `sha256rnds2`, `sha256msg1`, `sha256msg2` vs `sha256h`, `sha256h2`, `sha256su0`, `sha256su1` on `u32x4`. Give implicit register operands explicit arguments; document word order per instruction |
| `x86_64::popcnt`, `bmi1`, `lzcnt` | Keep `math::count_ones`, `trailing_zeros`, `leading_zeros` everywhere. A mark permits POPCNT, TZCNT or LZCNT respectively. Preserve narrow widths and the width result for zero. No second spelling for ARM baseline choices |

One data row per operation: module/name, typed inputs/result, required feature set, machine operation, operand order and fixed selector. For example `x86_64::clmul_lh | u64x2 × u64x2 → u64x2 | pclmul | PCLMULQDQ | left,right | 0x10`. Generate signatures and selection from the same rows. A related feature table records implications, target floors and probe bits. A new selector is a row and tests; a new encoding, implicit register or detector is real backend work. No arbitrary assembly, numeric opcodes, caller-chosen immediates, unchecked memory operands, privileged or state-changing instructions. No change to audited cryptography. A future `#cpu(x86_64::avx2)` could permit wider selection for existing vectors without changing their ABI. That still needs OS register-state checks, wide allocation, spills and transitions at calls; none of that work is planned here.

## Alternatives and precedents

Always-callable operations are best when a short portable expression already exists. `math::count_ones` is the model. For CRC, software carryless multiplication is the wrong fallback, and hoisting detection automatically requires specializing or copying the caller. Pairing implementations is attractive for a library with one public entry. It doesn't by itself let a program compose checked helpers or choose among three algorithms by input size. Automatic copies of every vector loop solve a different problem: they can't invent the CRC algorithm. A previous wide-vector experiment saved about 24% in a scanner but only 4.4% across the application. Don't duplicate code by default.

| Language | What transfers, and what doesn't |
|---|---|
| [Rust reference](https://doc.rust-lang.org/reference/attributes/codegen.html#the-target_feature-attribute), [1.86](https://blog.rust-lang.org/2025/04/03/Rust-1.86.0/), [detection](https://doc.rust-lang.org/std/macro.is_x86_feature_detected.html) | In Rust's 2024 edition a safe `#[target_feature]` function can be called safely from a function enabling at least the same features, including implications. This stabilized in 1.86, not an edition-only rule. `is_x86_feature_detected!` can fold to true but a positive test alone still needs `unsafe` at an ordinary call site. Kova checks that edge instead |
| [Zig](https://ziglang.org/documentation/master/#Conditional-Compilation), [build settings](https://ziglang.org/documentation/master/build.html) | `@import("builtin").target.cpu` and `-Dcpu` describe the compilation target; compile-time selection alone doesn't adapt a shipped executable |
| [Go](https://pkg.go.dev/simd/archsimd), [internal/cpu](https://go.dev/src/internal/cpu/cpu.go) | Experimental `GOEXPERIMENT=simd` exposes architecture-specific operations and recommends runtime checks. The standard library's internal flags account for OS support and allow disabling features for tests. Keep the explicit check, make it mandatory |
| [C with Clang](https://clang.llvm.org/docs/AttributeReference.html#target), [probe](https://clang.llvm.org/docs/LanguageExtensions.html#builtin-cpu-supports) | `target` selects instructions, `__builtin_cpu_supports` tests at runtime. Manual calls aren't proved guarded; multiversioning can supply a resolver on supported platforms |
| [C#](https://learn.microsoft.com/en-us/dotnet/api/system.runtime.intrinsics.x86.sse42.issupported) | `Sse42.IsSupported` reads naturally. Skipping it can give `PlatformNotSupportedException`, too late for a rarely tested CPU |
| [Swift](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/statements/#Conditional-Compilation-Block), [availability](https://docs.swift.org/swift-book/documentation/the-swift-programming-language/controlflow/#Checking-API-Availability) | `#if arch(arm64)` selects a target, not optional hardware. `if #available` checks API availability by platform version, not CPU bits; borrow its checked positive branch |

## Order of work and acceptance checks

1. **Checked calls and one vertical slice (built).** Parse and print the mark, resolve signatures, check direct calls and escapes, preserve requirements through reuse and optimization. Add the lazy detector, test controls and `x86_64::popcnt` selection for existing `count_ones`. Run a guarded bit counter on x86, ARM and wasm. Reject every way around the guard, including through generic callbacks. Check generated instructions and first-use races through a C library.
2. **IEEE on x86 (built).** Add PCLMUL selectors and the existing-vector register constraints in both build modes. Run the example's x86 and table paths; inspect for calls per multiply, lost guards and spills. Compare against the C loop before considering a library change.
3. **ARM and CRC-32C (built).** Add ARM probing and steps, then x86 CRC-32C. Run both polynomials, every tail, misaligned slices, streaming splits, forced baseline and foreign builds. Compare with the C loops before replacing them.
4. **Independent extensions.** Price and test shuffle, PMULL, AES and SHA separately against manual vectors, including register overlap. Integrate floor folding when `min_cpu` exists; test cross-builds, cache separation and removal of unused paths. No wide registers required.

For each task: avoid a new whole-program pass. Allocate feature metadata only for uses; link probes only for surviving queries. Compare development build instructions and memory on unrelated small and large programs, require identical output and no startup work. For users count checks outside and inside the loop, inspect both tiers and compare whole-buffer throughput and text size, not only the instruction latency.
