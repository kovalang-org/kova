# Design brief: a systems language for agents to write and humans to read

The language is Kova: files `.kova`, command `kova` ([Tooling](tooling.md#tooling)). The cases in `tests/cases/` show what the compiler builds today.

This brief holds who the language is for, its goals and its principles; [Design](#design) holds the decisions, one file per subject, each with why, what it costs and the alternatives considered. The design is finished through the compiler, not through more reading: a question is answered when the compiler reaches the feature it concerns.

## Who it is for

Agents write this language and humans read it. Every goal and decision below is judged against that.

- **The writer is an agent.** Length costs it nothing. It writes from habits learned in C, Rust, Zig, Go and TypeScript, usually without this brief in context, and it learns the language from the code around it and from compiler errors. So every rule that goes against a habit needs an error that names the fix.
- **The reader is a human reviewing a change**, often as a diff, with no compiler at hand. What a line does has to show on the line.
- **When the two disagree, the reader wins if the compiler can reject the habit and name the fix.** A retry costs an agent little. The writer's habit wins when the reader would gain nothing from the alternative.
- **What an agent writes is evidence.** What an agent writes first, unprompted, is evidence about the design. A dry run settles what argument can't. In a dry run, fresh agents given only the design each write a real program, such as a word counter, a JSON library, a key-value server or a library called from C, and log where they slipped, guessed or invented an API. The design files quote what they found; the programs and logs aren't published.
- **Many agents build at once**, each in its own worktree on one machine. Goals 1 and 2 follow from that.

## Goals

In priority order:

1. **Very fast compilation during development.**
2. **Low memory and CPU use per build**, so many agents can build in separate worktrees on one machine at once.
3. **Optimised for agents to write and humans to read** (see [Who it is for](#who-it-is-for)). Ease of typing doesn't matter. Fewer tokens is better, but not at the cost of readability.
4. **Performance on par with C and Zig.** This is an aim, not a claim about today's native backend. What the default build pays is listed under Costs accepted in [Builds](build.md#costs-accepted) and [Memory](memory.md#costs-accepted).
5. **A native C ABI with no separately installed Kova runtime.** A C caller uses an ordinary header and library ([C ABI](c-abi.md)); the build links the runtime support the library needs.

Later, not now: **programs with no OS**, as kernels and firmware. Nothing is built for them, and Go, the reference elsewhere, doesn't target them (Rust and Zig do). What is built keeps them reachable without a redesign: [Memory](memory.md#programs-with-no-os-kept-open) lists what is held open.

## Principles

These decided most of the individual questions.

- **Local reasoning.** A reader or agent can understand and edit a function from its body and the signatures it calls. Nothing changes at a distance.
- **One way per job.** If two forms do the same job, one of them doesn't compile, and the error names the other. The compiler enforces this, not a linter, because agents will otherwise write the forms they know from other languages. Where both forms are in the grammar and the change is only layout, brackets, braces or the side `null` is on in a test, the formatter writes the one form and there is no error. This is not minimalism: two constructs that do different jobs both stay. It holds for the language's forms; in `std` it means one function per job and no aliases ([The standard library](collections.md#the-standard-library)), and where calls to two different functions give the same result, both compile and the docs name the one to prefer.
- **Built for the common case.** The language and `std` cover what most programs of their kind need, at least 80% of them, judged from how such programs are written in Go, Rust, Python, Zig and C, not from the programs this project has written. Something is left out because few programs of its kind need it, or because it costs more than it gives, never because no program here has asked for it yet. The dry runs show how an agent writes a form, not which forms programs need. With *One way per job*, the common case has one form.
- **No shorthand unless it removes a chance to make a mistake.** Sugar that only saves typing is out.
- **A word on a line tells the reader something, or it isn't there.** Length is free when it informs: `mut`, `own`, `->`, `try` and `.clone()` each say what a line does. A word that stands at every use and says nothing new is noise: a reader learns to skim it, and skims the words that matter with it. Plain data is copied without a word for that reason ([Memory](memory.md)).
- **A block holds statements and has no value.** `return`, `break`, `continue` and `panic(…)` are statements. [`try`](errors.md#errors-and-absence) marks a call whose error can leave the function, wherever the call stands.
- **No hidden values.** No implicit globals, no implicit parameters, no default arguments. A name at a use site says where it comes from.
- **Failures are deterministic.** A bug should fail the same way every run and name its cause.
- **A panic the compiler can prove is a compile error, and only those.** Where a check of the language's own operations is made when a line runs (an index past a known length, a shift by the width or more, a literal out of range, a division by a constant zero), the compiler also rejects each case where that check fails every time, as many as it can see from the body and the signatures it calls. A `std` function's checks of its arguments are left to the run, which fails the same way every time and names the cause. A rule that rejects a right program to catch more is not one: the rest is left to the check when it runs.
- **Boring, and free to change.** Syntax close to C, Rust, Zig and Go so existing knowledge transfers; a spec small enough to hold in context. Before v1, breaking changes are allowed freely: the design is shaped as it is built.

## Design

One file per subject in `design/`. The subject files explain the decisions, their costs and the alternatives considered. Deferred ideas and open questions stay with their subject. The line under each title links related files. A rule that spans subjects has one home; the others link to it.

| File | Covers |
|---|---|
| [build.md](build.md) | Compilation, build resource use, build modes and checks |
| [memory.md](memory.md) | Ownership, moves, drops, borrows, views, arrays, slices and indexing, `indirect`, handle maps and handles |
| [strings.md](strings.md) | `String`, its text functions, UTF-8, interpolation, `std::Format`, text of bytes and `std::DecodeError` |
| [unicode.md](unicode.md) | `std::unicode`: properties, case, graphemes, display width, interpolation widths, the Unicode tables |
| [regex.md](regex.md) | `std::regex`: patterns, searches, groups by name and number, syntax, limits, engines |
| [generics.md](generics.md) | Interfaces, generics, function values, callbacks |
| [collections.md](collections.md) | `std` containers (`List`, `Map`, `Set`, `std::HandleMap`, heaps), lookups by key and `#also_mut`, sorting |
| [errors.md](errors.md) | `T!E`, `try`, optionals and narrowing, panics |
| [expressions.md](expressions.md) | Literals, numbers, operators, `==`, `std::Equality`, `std::Order`, `std::Hash`, `std::math` |
| [control-flow.md](control-flow.md) | One way per job, blocks, exits, `if`, `match`, loops, `let` and `var`, canonical forms |
| [modules.md](modules.md) | Names, calls, modules, packages, platform differences |
| [effects.md](effects.md) | Capabilities as parameters, `Io`, `main`, printing, streams, files, paths and names on the disk, clocks and time (`std::Duration`, `std::Instant`, `std::Timestamp`), processes and terminals, resources and cleanup |
| [security.md](security.md) | TLS, `std::x509` certificates, `std::crypto`, password storage |
| [concurrency.md](concurrency.md) | Tasks, `taskgroup` and `spawn`, channels, `std::Mutex`, `std::Cpu`, cancellation, limits and stops (`std::Stop`), signals, what is kept open |
| [http.md](http.md) | `std::http`: handlers, answers as values, streams, routing, limits, `std::httptest`; the client |
| [encoding.md](encoding.md) | `std::serde`: values to and from data formats, `serde::Presence`; `std::json`, MessagePack, CSV; compression; `std::checksum` |
| [c-abi.md](c-abi.md) | `c.h`, `export c fn`, raw pointers, layout, linking C |
| [javascript.md](javascript.md) | `export js fn`, what crosses between Kova and JavaScript, handles, promises, page events, `fetch`, `lock` |
| [tooling.md](tooling.md) | The formatter, `kova`, warnings, tests, the language server |
| [doc.md](doc.md) | `kova doc`: CLI bootstrap, exact lookup, search, documentation in source, `docs/` guides and recipes, `--json` |
| [samples.md](samples.md) | Sample programs; the calculator is `tests/cases/programs/calc`, the LRU cache `tests/cases/programs/lru` |

How the compiler implements it: [compiler/](compiler/README.md).
