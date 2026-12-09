# Compiler source

[MAP.md](MAP.md) indexes source files by directory. The [standard library](../lib/std/) has its own [public name index](../lib/std/API.txt); [runtime support](../lib/runtime/) is C built separately from Kova code.

## Pipeline

[main.zig](main.zig) parses flags and dispatches to [driver/](driver/). For a package build:

| Stage | Files |
|---|---|
| Load package | [driver/package_io.zig](driver/package_io.zig) reads sources; [package.zig](package.zig) reads the manifest and lists sources; [deps.zig](deps.zig) resolves dependencies. |
| Lex and parse | [lexer.zig](lexer.zig) turns text into tokens; [parser.zig](parser.zig) turns tokens into the syntax tree in [ast.zig](ast.zig). |
| Prepare checker inputs | [driver/diagnose.zig](driver/diagnose.zig) prepares the checker inputs. [driver/c_build.zig](driver/c_build.zig) reads `c.h` for files with `import c`; [driver/std_units.zig](driver/std_units.zig) loads the parts of `std` the build reaches. |
| Check and specialize | [checker.zig](checker.zig) and [checker/](checker/) collect declarations and check bodies; [generics.zig](checker/generics.zig) uses [instances.zig](instances.zig) to specialize the bodies a build needs before returning the [checked module](checked.zig). |
| Plan the image | [core/route.zig](core/route.zig) builds, links and runs a whole image; [core/plan.zig](core/plan.zig) reads its closure from the entry points and reports a construct it can't build yet. |
| Translate and verify | [core/build.zig](core/build.zig) compiles each admitted body: [core/translate.zig](core/translate.zig) translates checked computations into the typed graph of [core/graph.zig](core/graph.zig), and [core/verify.zig](core/verify.zig) checks it. |
| Select and encode | [core/mir.zig](core/mir.zig) selects instructions, [core/allocate.zig](core/allocate.zig) allocates registers and [core/emit.zig](core/emit.zig) lays out frames and encodes with [native/x86_64/encode.zig](native/x86_64/encode.zig), or for arm64 [core/emit_arm64.zig](core/emit_arm64.zig) with [native/arm64/encode.zig](native/arm64/encode.zig); [native/image.zig](native/image.zig) represents fragments and relocations. |
| Bind or link | [native/load.zig](native/load.zig) binds hosted code in memory. For a static executable, [native/static_link.zig](native/static_link.zig) supplies the bundled inputs, [native/static_bind.zig](native/static_bind.zig) resolves symbols and [native/elf.zig](native/elf.zig) writes the file, or [native/macho.zig](native/macho.zig) for macOS. [native/system_cc.zig](native/system_cc.zig) prepares native objects for system C linking. |

The driver can format after parsing: [format.zig](format.zig) prints syntax trees with [doc.zig](doc.zig). After checking, [driver/run_tests.zig](driver/run_tests.zig) runs test images and [driver/native_build.zig](driver/native_build.zig) links and launches programs. For system-linked builds, [c_side.zig](c_side.zig) generates checks of the C compiler's view of `c.h`, and [objects.zig](objects.zig) compiles and caches package C and side files. [c_exports.zig](c_exports.zig) writes the public header for a Kova library.

## To change X, start at Y

| Change | Start here |
|---|---|
| New syntax | [lexer.zig](lexer.zig), [parser.zig](parser.zig), [ast.zig](ast.zig) (child traversal is `ast.walk`), then [format.zig](format.zig) and the corresponding checker subject. |
| New error or fix | The parser or checker subject that enforces the rule; [diag.zig](diag.zig) holds the diagnostic and edit data. For a spelling from another language, add a row and handler in [checker/habits/](checker/habits/); [checker/habits.zig](checker/habits.zig) defines call shapes and hooks. |
| A `std` intrinsic | The declaration in [std/](../lib/std/), its compiler recognition in [checker.zig](checker.zig) or the checker subject, and its body in [core/intrinsic.zig](core/intrinsic.zig) or `std::os` binding in [core/os.zig](core/os.zig). |
| Graph operation | [core/graph.zig](core/graph.zig) for the form, [core/translate.zig](core/translate.zig) for producers, [core/verify.zig](core/verify.zig) for invariants, then selection in [core/mir.zig](core/mir.zig). |
| x86 instruction selection | `select` in [core/mir.zig](core/mir.zig), [core/emit.zig](core/emit.zig) for frames, with [encode.zig](native/x86_64/encode.zig) for instruction bytes. |
| Another target or host | [target.zig](target.zig) holds the `Target` a build is for and what follows from it; [host/](host/) holds everything that asks which machine `kova` runs on ([Target and host](design/build.md#target-and-host)). |
| Runtime C | [runtime/object.c](../lib/runtime/object.c) and the subject headers its `prelude.h` lists: `core/` on every system, `os/` per OS behind [os/sys.h](../lib/runtime/os/sys.h), `arch/` per processor; [build.zig](../build.zig) builds the hosted and static bundles. C supplied by `std` has its own [manifest](../lib/std/kova.toml). |
| Case | [Case format](../tests/cases/README.md): one directory per case, with output checked against `expected.txt`. |
| Benchmark | [Benchmark runner and workloads](../bench/README.md). |
| Native probe | [Probe runner and fixtures](../tests/probes/README.md), for machine, ABI, linking and launch checks. |

## Split structs

The root file holds the fields, driver and method aliases. In the checker, put subject logic in [checker/](checker/) and its state in that file's `CheckerState` or `LocalState`. Call a helper in the same file as `f(c, …)` and a method in another file as `c.f(…)`, through the alias on `Checker`.

## Tests

Run `python3 tools/test.py fast` from the repository root for the checks routed by your changes. Use `--filter=<case>` to add a case or `--dry-run` to see the plan. See the [test tiers](../tools/gate/README.md#toolstestpy) for whole-corpus checks.

From the repository root, `zig build test` runs inline Zig tests and checks that the source map is current (Python 3). An end-to-end test of a second or more, which no case can show, goes in its file's `slow_tests` struct: `zig build test-slow` runs those alone, and `zig build test` leaves them out. If a test file and `expected.txt` can show the behavior, add a case and run `zig build cases -Dfilter=<case>`. Use a [native probe](../tests/probes/README.md) only for what the snapshot cannot show; run it with `zig build native-probes -Dfilter=<family>`. [tools/difftest.py](../tools/difftest.py) drives the seeded comparison of native tiers against recorded results (`zig build difftest`). Regenerate the map from the repo root with `python3 tools/src_map.py` after adding, moving or removing a source file or changing a `//!` summary.
