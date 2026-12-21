# Builds

Part of the [design brief](README.md). Related: [Tooling and tests](tooling.md#tooling) (commands and diagnostics), [C ABI](c-abi.md#building-and-linking) (`c.h`, system links and C hosts). How the compiler and runtime do it: [Builds: implementation](../src/design/build.md).

## Compilation

- **Kova makes code for x86-64 and arm64 Linux and for macOS on Apple silicon with its own native backend, in two tiers: fast for development, optimising for release.** Both generate machine code from the same [core form](../src/design/core.md), so they share evaluation order, drops and checks. Kova is never translated to C and there is no fallback backend.
- **The compiler is written in Zig.** No garbage collector, so a compile job's memory is an arena freed in one step; tagged unions, so a new syntax-tree node lists every `match` that must change.
- **Types are inferred inside function bodies, never across them.** Each body type-checks on its own from the signatures, so checking is parallel and cacheable.
- **The fast tier generates machine code one function at a time, keeps values in registers and lowers checks inline.** Edit-test cycles stay short, with no external compiler and no call on a check's passing path. It can also inline small, call-free declared operators without losing their panic frames.
- **No macros and no unrestricted compile-time execution.** Both defeat local reasoning and fast builds.
- **Generics are constrained by interfaces and checked once, at the definition; each type-argument substitution compiles to its own code.** Errors appear where the mistake is, and the code is concrete, with no generic runtime dispatch.
- **Release specialises a function for a callback known at the call** (an anonymous function, a declared function such as `User.younger_than`, or a callback passed through the caller). The copy calls its target directly, which gives the optimiser something to inline; development skips the extra compile work.
- **No circular imports between modules.** The build is a simple graph of modules.
- **Unfinished code builds in development and fails `--release`.** Unused variables are warnings in a development build and errors with `--release` ([Tooling](tooling.md#tooling)). So is every error in the body of *unrelated code*: a function that no test, `main` or `export fn` of the package being built reaches through calls. The parse (with Go's `for … := range`, `x := v` (in an `if`'s header too), `return 0, err` and `a, b = b, a`, which are read only to pick their fixes: by the loop's type; by whether the name is declared already, what the value is and whether it changes; by the result type; by whether it swaps), the imports and every declaration (a signature, a type's fields, a duplicate, a missing import) stay errors, since every body is checked from the signatures. An agent can run a test in the middle of a change, and nothing unfinished ships.
- **`kova check` and `kova test` count the same code as reached**, so they report the same errors and warnings; `--release` is the gate.
- **Code is generated only for what a build's entries reach; release still checks every body.** Unreached code costs no machine code, but its errors still block release.

## Build resource use

The machine-wide job pool and loading one body per job are goals (planned); the rest holds.

- **`kova check` parses and checks without generating code.** Most iterations need only the errors.
- **A build doesn't check `std`.** The compiler ships `std`'s declarations and bodies checked, as one [closed library](../src/design/build.md#standard-library-declarations-image) it maps read-only and reads only as far as the build touches; hello reads about 400 KB of it. Another target, `--std=<dir>` or a damaged install prepares the same library once into the cache directory. A package can't change what a `std` body sees, so `std` is checked once per compiler, not once per build.
- **Builds follow demand.** A pure in-memory test compiles only the functions it reaches; tests that need a system link share one executable, so they pay for one link, not one per test.
- **`kova test` discovers and builds one selection per invocation.** `kova test src/net src/cache --name=hit --name=miss` runs tests named `hit` or `miss` under either path. Paths must belong to one package. Each path and each exact name must match at least one selected test, so a stale selector cannot hide behind a successful one. Overlapping selections run once in package order. `--list` uses the same selection without building.
- **`kova test --release` runs every selected test fresh in the release tier**, so tests exercise release code generation even when a development run passed. [Test-pass caching](tooling.md#tests) is separate.
- **A compiler process per build; processes coordinate through the cache directory** (`$XDG_CACHE_HOME/kova/`, its size set by `KOVA_CACHE_MIB`). No service to start, crash, or fall out of step with a worktree's compiler version.
- **One store for per-body results across worktrees and compiler versions.** The compiler builds [kstash](../vendor/kstash/VENDOR.md) from source as a Kova package, so the store shares the compiler’s runtime. The compiler identity belongs in each key, not the directory name: old builds compete for the same space rather than each keeping a full cache. Development `kova check`, `build`, `run` and `test` reuse clean body summaries from the [store](../src/design/build.md#machine-caches) by default. `KOVA_CACHE=0` or `--no-cache` disables it. A diagnostic or pending rewrite means the body must be checked again.
- **Reuse development machine code one body at a time.** Changing one callee need not rebuild its callers: the key covers the resolved declarations visible under names the body mentions, and the full key of any operator that could be inlined. The checker tests type and signature slots against a bitset built from those declarations and their fingerprinted dependencies. Reads it cannot prove this way still go through the full containment check. A declaration read outside the key prevents publication. Checked bodies retain numeric slots, so their keys also bind slot numbers along those dependencies and for the declarations every body can read. They also bind the slots of generic instances already built while resolving declarations: an unrelated signature can change which instance gets a slot first. A fragment keeps symbolic references, not addresses from the last build. The compiler still resolves declarations, follows calls, checks uses across bodies and links the image anew. Release and sanitizer builds bypass the store.
- **An unchanged development executable can be reused without checking or linking.** For a plain, single-program Linux `build`, the compiler repeats target discovery and validates an exact build receipt. The receipt binds the invocation, environment, compiler and installed inputs, the ordered package catalog and manifests, and the bytes of the sources actually read. Environment order and shell bookkeeping (`SHLVL`, `_`, `OLDPWD`) do not matter; duplicate names prevent reuse. All other assignments count, including `PWD`, which GCC can record in debug information. A new file can change name lookup even if no old file changed. For C, the compiler also needs complete, still-valid observations of headers, tools and link inputs, including earlier search candidates that were absent. An uncertain observation, pending rewrite, requested audit or missing cache data means an ordinary build, not a guessed hit.
- **Only a successful build publishes a receipt.** The compiler hashes the private executable before publishing it. After publication it atomically records the digest, length and rendered warnings, not a copy of the executable. Under the same directory lock used for publication, a repeat build hashes the current output. A match replays the warnings and reports the path without rewriting the file. A missing, unreadable, changed or non-executable output requires an ordinary build, which can still reuse cached bodies.
- **One machine-wide pool of job tokens, sized to the core count** (planned). Ten builds at once share the cores without oversubscribing them.
- **A build keeps signatures in memory and loads one function body per job** (planned). Peak memory tracks the job count and the largest function, not the program's size.
- **Pure Kova needs no C toolchain.** `kova run` and `kova test` load the program in memory; `kova build` writes a static executable with Kova's own linker, using precompiled runtime and `std` support shipped with the compiler. Program C and sanitizer builds link through the [system C compiler](c-abi.md#building-and-linking).

## Build modes and checks

- **The checks are defined once, and failing one is always a bug.** They cover integer overflow, bounds, narrowing conversions, shift amounts and division by zero. A `panic(…)` is not one: the writer wrote it out, and `checks = false` leaves it in. Nor is a stale handle: `std::HandleMap` checks it in every build ([Memory](memory.md)), since without it a stale handle reads another live item, and the check costs about 3% of a lookup.
- **Development builds and the default release build keep checks on.** A failed check panics; optimisation preserves the first panic and preceding effects.
- **`std`'s lowest layer reads an item and adds without a check where its code proves the bound**, with a line that says why (`ptr::item`, private to `std`, and the wrapping `+%`, `-%`, `*%`). These shared hot paths (sorting, map tables, list and handle-map counts) are where removing a redundant check lets the optimiser simplify the whole function; elsewhere the checked operation stays.

### Sanitizers and the checking heap

- **`--sanitize` builds the runtime's, `std`'s and the package's C with AddressSanitizer, LeakSanitizer and UndefinedBehaviorSanitizer; `--sanitize=thread` uses ThreadSanitizer instead.** The first report fails the run. Both use Clang and the system's C library, even for pure Kova, on Linux and macOS, and compile the runtime per build, where any other build with C for the host links the runtime the install carries. macOS's AddressSanitizer has no LeakSanitizer, so there `--sanitize` reports no leaks. `--sanitize` honours `$CC` only when it names a Clang driver; a sanitized library needs a host linked with the same sanitizer.
- **Under `--sanitize`, native Kova checks each access through a pointer against AddressSanitizer's shadow memory**, which covers Kova heap blocks and instrumented C. Under `--sanitize=thread`, ThreadSanitizer also sees native Kova loads and stores through pointers, so it can report races between native tasks or between Kova and C; there Kova calls nested more than 32Ki deep are a stack overflow, caught before ThreadSanitizer's own fixed-size call stack would overflow. Native stack frames get no redzones, and UndefinedBehaviorSanitizer instruments only C.
- **The checking heap is a separate lane, not stacked with the sanitizers.** It counts live Kova allocations when an entry returns, catches invalid frees and samples stale heap accesses with guarded blocks. The cases run under it.

### Release settings

- **A release build has three settings**, read only from the manifest of the package being built into the binary: `checks` (default `true`), `optimize` (`"speed"` by default, or `"size"`) and `min_cpu` (by default the baseline every chip of the architecture has).
- **`min_cpu` sets the oldest CPU the binary runs on**, such as `"v3"` for x86-64 with AVX2. Development builds always use the baseline.
- **`checks = false` removes the checks from the whole binary, dependencies included.** A dependency can't turn checks off for you. Overflow then wraps, and every other failed check is undefined behaviour, as in C.
- **There is no per-package or per-scope switch.** An author who has proved a hot spot safe uses an unchecked operation, a function named for it on its own line (`std`'s `ptr::item`), which applies in every build.
- **Tests always run with checks on**, with `--release` too.
- **Development builds add diagnostics:** error traces, fuller panic messages and an executable symbol table. Release omits them; `--internal-symbols` keeps the symbol table.

```toml
[release]
checks   = false      # default true
optimize = "size"     # default "speed"
min_cpu  = "v3"       # default: the baseline
```

## Costs accepted

- A runtime check on every checked operation the compiler cannot prove safe. Checks stay on by default; with `checks = false`, what ships is not what the tests ran, and failed checks other than overflow are undefined behaviour.
- One backend, no portability fallback: another target needs a port of the native backend. The [frozen release C](../bench/README.md#frozen-c-reference) is a measurement reference, captured once and not published; it is not a build input.
- Release speed is a target, not a condition for keeping one backend: at most 2× frozen C at `-O2`, aiming at 1.5×. A workload over 2× gets a follow-up.
- A C front end that must keep up with system headers; a system toolchain for [program C and C hosts](c-abi.md#building-and-linking), and Clang for [sanitizer builds](#sanitizers-and-the-checking-heap).
- A built-in ELF linker to maintain; a full link does work that grows with program size.
- A cold build pays to key and store body results without reusing them. The compiler fingerprints declaration interfaces without their source positions. A stored result with absolute source locations misses when its body moves. Checked bodies also refer to declarations by number, so changing the declaration table can invalidate them even when the symbolic machine code is reusable.
- The bundled allocator trades larger executables and more resident memory on some buffer-growth workloads for less mapping churn and better reuse across size classes. In ordinary in-memory runs and tests, and in ordinary links beside glibc or `libSystem`, it serves only the runtime; C keeps libc's allocator. A cross-built static Linux executable uses the bundled allocator for both the runtime and its C. On macOS the bundled heap cuts the time of allocation-heavy programs by up to 44% for about 75 KB per executable.
- No native stack redzones or stack lifetime poisoning. A stale stack view or a raw-pointer write within live memory can escape the [checking lanes](#sanitizers-and-the-checking-heap). Sanitized runs are slower (6.5× on the lru benchmark); ordinary builds pay nothing for sanitizer checks.
- A binary built for a higher `min_cpu` can fault on an older chip; it does not adapt at startup.
- Specialising for a known callback compiles another body and can grow code. Compiling only reached bodies means a fault only code generation would find can first show up when a new entry reaches it.

## Alternatives considered

| Idea | Why not |
|---|---|
| Checks always on, with no way to remove them | Can't reach C speed without unchecked operations scattered through the code |
| Overflow checked in development and wrapping in release, as in Rust | An overflow that panics in tests silently wraps in production, by default |
| Zig's four named build modes | The names hide two independent choices: checks, and speed or size |
| A per-scope or per-package switch for checks | A reader couldn't tell what `xs[i]` does from the code |
| Compiling to C, for release or for every build | Two backends to keep in step, and a C compiler on every build machine; vectorisers gave no measurable gain on the checked workloads |
| LLVM as the backend | Links a C++ library of hundreds of MB, whose API changes each release, into `kova`, and is slow at `-O0` (why Zig and Rust's Cranelift have their own development backends); for release it showed no measurable gain over C at `-O2` |
| Reading `c.h` with the installed Clang (`-ast-dump=json`) | Every machine that checks a program with C would need Clang; about 3 runs and 8 MB of JSON per header, and the layouts aren't in the output |
| Bundling a C compiler into `kova`, as Zig bundles Clang | Over 100 MB and a pinned Clang version; `CC="zig cc"` gives the same to whoever wants it |
| Hoisting a loop's checks by panicking before the first pass of a loop sure to fail | Failures are deterministic: what a loop wrote before its failing pass is there, whatever the optimiser does. Checked numeric loops cost 1.6–2.1×; testing the bound before the loop, `if n > a.len() { panic(…) }`, lets the optimiser drop the checks inside |
| A compiler service (daemon) per machine | Lifecycle and crash handling, unreachable from a sandboxed agent, and version skew between worktrees |
| Trace every checker read to discover a key | The next build has to validate a transcript including failed lookups. Fingerprinting resolved declarations up front gives a key before checking; checking containment catches omissions without storing or replaying a trace |
| A file or module as the unit of reuse | An unrelated addition can invalidate every importer. Coarse keys retained only 44–91% of the available hits in edit replays |
| LMDB or libmdbx for per-body results | Stale readers can prevent space reuse in LMDB, and a writer dying on macOS can leave the lock held. Publishing to a full store with libmdbx cost about three times as much as with SQLite |
| Immutable packs of bodies by file | Which bodies the image needs varies by build. With 12 concurrent cold builds, publishing packs took 440–470 ms against 61–68 ms for SQLite |
| SQLite for per-body results | In a 5,000-body workload with 12 concurrent builds, kstash spent about 3 ms per edit on storage against 7–8 ms for SQLite with a write-ahead log. The store needs neither transactions across keys nor durable writes: a lost entry costs a recompile |
| The compiler written in Go | Garbage collection roughly doubles memory per build; no sum types, so a missed `switch` case is silent |
| The compiler written in Rust | Slow builds and heavy disk use while many agents work on the compiler |

### Not yet

- Other targets: each needs a port of the native backend.
- One shared copy of generic code in development builds: a second compile strategy; bodies stay parametric so it remains possible.
- Patching the binary in place instead of relinking: when link time is measured and matters.
- One binary that detects CPU features at startup and picks a fast path: needs per-function feature markers.
- A self-hosted compiler: it would test the language at compiler scale; nothing depends on it.
