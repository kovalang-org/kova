# Compiler source

The compiler is the Kova package at the repository root ([kova.toml](../../kova.toml)), whose command is [cmd/kova](../../cmd/kova/main.kova). Paths below are under `src/`; a path without a directory is a file of the package itself. The [standard library](../../lib/std/) has its own [public name index](../../lib/std/API.txt); [runtime support](../../lib/runtime/) is C built separately from Kova code.

Design notes: [Builds](build.md), [Later checks](later-checks.md), [Checked facts](facts.md), [Core SSA](core.md), [Core lowering](core-lowering.md), [Optimiser](optimiser.md), [Machine form](machine.md), [WebAssembly](wasm.md). What users see is in the [language design](../README.md).

## Pipeline

`start.kova` picks the command and `command_line.kova` parses its flags. `check_command.kova`, `build_command.kova`, `run_command.kova` and `test_command.kova` drive the commands. For a package build:

| Stage | Files |
|---|---|
| Load package | `package_io.kova` reads sources; `package/` reads the manifest, lists sources and resolves dependencies. |
| Lex and parse | `lexer/` turns text into tokens; `parser/` turns tokens into the syntax tree in `ast/`. |
| Prepare checker inputs | `c_input.kova` and `c_build/` read `c.h` for files with `import c`; `std_units.kova` loads the installed declarations of `std`, `source_std.kova` prepares them from source, and `checker/std_reach.kova` picks the parts the build reaches. |
| Check and specialize | `checker/check_package.kova` collects declarations and checks bodies, in one walk over each body (`checker/walk*.kova`) that asks the rules (`checker/rules*.kova`); `checker/` also specializes the bodies a build needs before returning the checked module in `checked/`. |
| Check a part again | For eligible development checks, `slice/` finds what an edit can have changed by the `index/` that an earlier check left in a file of `reuse/` ([Later checks](later-checks.md)). |
| Plan the image | `core/plan.kova` reads the image's closure from the entry points and reports a construct it can't build. |
| Translate and verify | `core/translate.kova` translates checked computations into the typed graph of `core/graph.kova`, and `core/verify.kova` checks it. |
| Optimise | `opt/` holds the passes and their order. |
| Select and encode | `mir/` selects instructions, allocates registers, lays out frames and emits, with the encoders in `abi/x86_encode.kova` and `abi/arm_encode.kova`; `image/` represents fragments and relocations. `native_pipeline.kova` runs these stages over the plan, reusing `std`'s [packs](build.md#precompiled-kova-in-std). For a page, `wasm/` writes a graph's code instead of `mir/` ([WebAssembly](wasm.md)). |
| Bind or link | `link/load.kova` and `hosted/` bind and run code in memory. For a static executable, `link/static_link.kova` names the bundled inputs, `link/bind.kova` resolves symbols, `link/layout.kova` lays the image out, and `link/elf.kova`, `link/macho.kova` or `link/pe.kova` writes the file. `c_build/system_link.kova` links a program with C. `link/wasm/` writes, reads and links [WebAssembly objects](build.md#wasm-objects). |

`kova check` formats after parsing: `parser/format.kova` prints syntax trees with `doc/`. For system-linked builds, `c_build/side.kova` generates checks of the C compiler's view of `c.h`, `c_build/compile.kova` compiles and caches package C and side files, and `c_build/exports.kova` writes the public header for a Kova library. `llvm/` writes LLVM IR from core instead, for comparing results (`--internal-llvm`).

Parsing, checked formatting and `checker::check_package` take sources in memory, without `io`. The caller reads files and headers. A keyed prefix read verifies the row's checksum against its type and index. `tables/native_row_checks.kova` remembers the last successful key under a lock. Synchronous JavaScript exports cannot wait for a lock, so `tools/playground/tables/row_checks.kova` keeps only section counts and repeats the same check on every keyed read.

Deep walks in `parser/`, `checker/` and `tables/` pass their state and result to typed continuations. Each module's `native_stack.kova` starts a 64 MiB thread and joins it before returning the borrows. The parser turns every 32 levels, still subject to `MAX_DEPTH`; other walks test `host::stack_low()` before large frames. For an in-memory browser build, `tools/playground/` supplies `bounded_stack.kova` in place of those files and `host/fresh_stack.kova`. It tests `std::stack::is_low()` before continuing on the same stack. Low space ends the instance with a panic. This guards linear memory, not the browser's own call stack.

For a new walk, keep the continuation beside the walk. Give both stack files the same launch method. Only the native file needs a `c fn`: the C call must name the callback beside its borrows so the compiler can check their types and modes. `tools/stack_policies.py` checks the methods and the bounded guards.

## To change X, start at Y

| Change | Start here |
|---|---|
| New syntax | `lexer/`, `parser/` and `ast/`, then `parser/format.kova` and the checker file for the subject. |
| New error or fix | The parser or checker file that enforces the rule; `diag/` holds the diagnostic and edit data, `fixes.kova` and `apply.kova` apply edits. |
| A `std` intrinsic | The declaration in [lib/std](../../lib/std/), its recognition in `checker/`, and its body in `core/recipes.kova` or its `std::os` binding in `core/os.kova`. |
| Graph operation | `core/graph.kova` for the form, `core/translate.kova` for producers, `core/verify.kova` for invariants, then selection in `mir/`. |
| Instruction selection | `mir/`, with `abi/` for instruction bytes and calling conventions; `wasm/` for a page. |
| Another target or host | `target/target.kova` holds the `Target` a build is for and what follows from it; `host/` holds what asks which machine `kova` runs on ([Target and host](build.md#target-and-host)). |
| Runtime C | [runtime/object.c](../../lib/runtime/object.c) and the subject headers its `prelude.h` lists: `core/` on every system, `os/` per OS behind [os/sys.h](../../lib/runtime/os/sys.h), `arch/` per processor. [tools/build_runtime.py](../../tools/build_runtime.py) and [tools/build_darwin.py](../../tools/build_darwin.py) build the static bundles. C supplied by `std` has its own [manifest](../../lib/std/kova.toml). |
| Case | [Case format](../../tests/cases/README.md): one directory per case, with output checked against `expected.txt`. |
| Benchmark | [Benchmark runner and workloads](../../bench/README.md). |
| Native probe | [Probe runner and fixtures](../../tests/probes/README.md), for machine, ABI, linking and launch checks. |

## Tests

Run `python3 tools/test.py fast` from the repository root for the checks routed by your changes. Use `--filter=<case>` to add a case or `--dry-run` to see the plan. See the [test tiers](../../tools/gate/README.md#toolstestpy) for whole-corpus checks.

Unit tests sit beside the code in `*.test.kova`. If a test file and `expected.txt` can show the behavior, add a case instead. Use a [native probe](../../tests/probes/README.md) only for what the snapshot cannot show; run one with `python3 tests/probes/run.py <kova> --filter=<family>`. [tools/difftest.py](../../tools/difftest.py) drives the seeded comparison of native tiers against recorded results. `python3 tools/dev_compiler.py` builds the working tree's compiler for running by hand.
