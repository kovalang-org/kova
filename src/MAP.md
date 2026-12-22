# Compiler source map

Source files by directory, with summaries from `//!` headers when present.
Regenerate from the repo root with `python3 tools/src_map.py`.
See [Compiler source](../design/compiler/README.md) for the pipeline and entry points.

## src/

- [`api.zig`](api.zig) — The syntax-level public surface of a package, for the documentation command and symbol lookup.
- [`apply.zig`](apply.zig) — Applies the diagnostic edits selected by `kova check --apply=code,...` (`driver/fixes.zig`).
- [`arena_backing.zig`](arena_backing.zig) — The allocator behind the compiler's short-lived arenas and tables: the C heap, which keeps the memory one frees for the next.
- [`ast.zig`](ast.zig) — The syntax tree of one file, as written.
- [`body_store.zig`](body_store.zig) — Machine-wide store for immutable per-body results.
- [`bug_report.zig`](bug_report.zig) — Where a bug in kova is reported, and the words every message about one ends with.
- [`c_cache.zig`](c_cache.zig) — Eviction of C build cache entries.
- [`c_exports.zig`](c_exports.zig) — The public C declaration of a Kova library.
- [`c_header.zig`](c_header.zig) — Compiler-side calls to the C header reader ABI.
- [`c_header_cache.zig`](c_header_cache.zig) — Two lookups: a small discovery record names the last observed closure; the table itself is content addressed.
- [`c_header_profile.zig`](c_header_profile.zig) — Include discovery and target selection for C header reads.
- [`c_header_reader.zig`](c_header_reader.zig) — Read a package's `c.h` with Aro into the declaration table used by the checker and C side file.
- [`c_header_shim.zig`](c_header_shim.zig) — C entry for the Aro header reader.
- [`c_header_table.zig`](c_header_table.zig) — The declarations and diagnostics of a C header, independent of the reader and checker.
- [`c_header_test.h`](c_header_test.h)
- [`c_header_wire.zig`](c_header_wire.zig) — Binary encoding shared by the C reader ABI, C cache and embedded std tables.
- [`c_include_closure.zig`](c_include_closure.zig) — An include cache hit requires the files the preprocessor observed to be unchanged, and the earlier candidates it missed to still be absent.
- [`c_namespace.zig`](c_namespace.zig) — Private linkage names of the native code a system link takes, apart from the C names a program's C reserves; the runtime keeps its own names (`runtimeClash`).
- [`c_side.zig`](c_side.zig) — The side file of a package's `c.h` (src/design/build.md, Implementation): `#include` of it, then a `_Static_assert` for each `c::` name the program uses, that the C compiler reads it as the table did: function types, including the size, sign and rank of integers and of ones behind pointer parameters and results; constants; scalar typedefs and enums; and record layout (size, alignment and each field's offset, size and kind).
- [`c_symbols.zig`](c_symbols.zig) — Internal C symbols.
- [`c_table_fixture.zig`](c_table_fixture.zig) — Native parity fixture for the archive and its Kova consumer.
- [`c_target.zig`](c_target.zig) — C preprocessor check that the toolchain's widths and byte order match the target.
- [`c_tools.zig`](c_tools.zig) — Tool lookup and identity for C builds and their caches.
- [`c_type_spelling.zig`](c_type_spelling.zig) — Type spellings for C declarations and entry diagnostics.
- [`cache_quota.zig`](cache_quota.zig) — Disk budgets for disposable build caches, in logical bytes (not filesystem overhead).
- [`cases.zig`](cases.zig) — The case runner executes native test, program and host actions against expected.txt.
- [`cases_time.zig`](cases_time.zig) — Wall and CPU measurements for the case runner and its in-process fix rechecks.
- [`cflags.zig`](cflags.zig) — C flags for linked runtime support, package C and side files.
- [`checked.zig`](checked.zig) — The checked tree: what the checker produces and lowering consumes.
- [`checker.zig`](checker.zig) — Syntax trees to the checked tree.
- [`deps.zig`](deps.zig) — A package's dependencies (design/modules.md, Packages).
- [`diag.zig`](diag.zig) — Diagnostics are data: a stable short name, a place, a message and an optional fix.
- [`diff.zig`](diff.zig) — A line diff by longest common subsequence.
- [`doc.zig`](doc.zig) — A document pretty printer in the style of Wadler and Prettier.
- [`doc_index_gen.zig`](doc_index_gen.zig) — Host build tool: extract the embedded topics and std API into a compact search index, and index `std`'s source for a build that leaves its bodies unread (`std_index.zig`).
- [`entry.zig`](entry.zig) — The requested build entry: tests, program or library.
- [`facts_census.zig`](facts_census.zig) — Opt-in integrity checks and retained-storage accounting for exported facts.
- [`facts_obligations.zig`](facts_obligations.zig) — Qualification-only ownership inventory.
- [`fixture_schema.zig`](fixture_schema.zig) — Prints the wire schema of the seam fixtures framed by `driver/fixture_rows.zig` (codec: `checker/std_prefix_wire.zig`), by reflection over their declared row types, for implementations that read or write those files.
- [`format.zig`](format.zig) — The formatter.
- [`graph_kernel.zig`](graph_kernel.zig) — Standalone driver for the recorded core graph kernels.
- [`instances.zig`](instances.zig) — Visit a checked body for specialization: resolve its types, calls and tables.
- [`io_backend.zig`](io_backend.zig) — Choose the runtime's real-I/O backend for a checked executable.
- [`io_failure.zig`](io_failure.zig) — A failed read or write of a file, as `kova` reports it: the operation, the path and a fix (design/tooling.md, Tooling).
- [`lexer.zig`](lexer.zig) — Source text to tokens.
- [`main.zig`](main.zig) — The `kova` command: parse flags and dispatch to the package driver.
- [`mir_replay.zig`](mir_replay.zig) — Command-line entry point for the MIR allocation replay.
- [`object_symbols.zig`](object_symbols.zig) — The external symbols of a compiled object, ELF or Mach-O, by C name and what the object does with each: what checks of the program's C names read, before the link.
- [`objects.zig`](objects.zig) — Compile and cache objects for manifest-listed C sources and `c.h` side files.
- [`package.zig`](package.zig) — What a command reads from the directory it is given: a package, `kova.toml` beside a `src/` directory, whose files directly in `src/` are the package's root module, imported by the package's name, and each directory below a module named by its path, as `wordfreq::text` for `src/text/` (design/modules.md, Packages).
- [`package_store.zig`](package_store.zig) — A package directory in store-v1 names immutable kstash blocks.
- [`parser.zig`](parser.zig) — Tokens to a syntax tree.
- [`password_kdf_test.c`](password_kdf_test.c)
- [`precompiled.zig`](precompiled.zig) — Target support and install paths for the hosted libraries and static link inputs.
- [`result_hashes.zig`](result_hashes.zig) — `KOVA_INTERNAL_RESULT_HASHES=FILE`: sorted, tab-separated results beside their keys.
- [`runtime_index_gen.zig`](runtime_index_gen.zig) — Host build tool: specialize the static link to each installed runtime bundle.
- [`scratch_arena.zig`](scratch_arena.zig) — A bump arena with one user: a command's arena (`main.zig`) and the compiler's scratch that dies at a pass or body boundary.
- [`seam_wire.zig`](seam_wire.zig) — Command-local destinations for compiler seam observations.
- [`std_artifact.zig`](std_artifact.zig) — Common header, lookup and publication of installed std packs and declarations.
- [`std_c.zig`](std_c.zig) — Embedded `std` C headers and sources, with per-module materialization and object caching.
- [`std_c_slots.zig`](std_c_slots.zig) — Ordered C module slots shared by the installed std assets and runtime.
- [`std_c_tables.zig`](std_c_tables.zig) — Read the embedded C declaration tables of std, one per target.
- [`std_c_tables_gen.zig`](std_c_tables_gen.zig) — Generate the C declaration tables of embedded `std`'s `c.h`s, one per target.
- [`std_index.zig`](std_index.zig) — An index of `std`'s files that lets a build read only the function bodies it checks (src/design/build.md, Implementation).
- [`std_pack.zig`](std_pack.zig) — The installed standard library's development fragments.
- [`std_prefix_image.zig`](std_prefix_image.zig) — The read-only container for the host's closed std declarations.
- [`std_reach.zig`](std_reach.zig) — What a build reaches of `std`, part by part (src/design/build.md, Implementation): a module of `std` is reached where a file of the build names it, and a file of `std`'s names count only from the parts of it the build can use.
- [`store.zig`](store.zig) — Machine-local, disposable cache for compiler artifacts.
- [`system_cc.zig`](system_cc.zig) — Native code for the system C driver's link: beside the host's C library, or, for another Linux, the bundle's musl; on macOS, Apple's linker beside `libSystem`.
- [`target.zig`](target.zig) — The target a build is for, `Target { arch, os }`, what follows from it, the layout every target shares, and the target words of file and module names (design/modules.md, Platform differences).
- [`thread_owner.zig`](thread_owner.zig) — Whose work a thread runs, for the single-user arenas (`scratch_arena.zig`).
- [`world_cache.zig`](world_cache.zig) — Package results by world.

## cases

- [`actions.zig`](cases/actions.zig) — Run case tests, programs, pseudo-terminal sessions and C library hosts.
- [`case_files.zig`](cases/case_files.zig) — Read case metadata, parse fixture words and prepare local dependencies.
- [`checks.zig`](cases/checks.zig) — Compare snapshots and check formatting, fixes and case name rules.
- [`pool.zig`](cases/pool.zig) — Run supervised case workers and collect their results in case order.
- [`report.zig`](cases/report.zig) — Format runner output and define the tally, lane and timing receipts.
- [`trace.zig`](cases/trace.zig) — Raw action receipts for comparing two compiler installs.

## checker

- [`body_identity.zig`](checker/body_identity.zig) — Symbolic names from declaration and interning facts.
- [`body_receipt.zig`](checker/body_receipt.zig) — Checked-body observations.
- [`body_replay.zig`](checker/body_replay.zig) — A declaration can reach the image planner with only its formals, recipe requests and resolved calls.
- [`branch_let.zig`](checker/branch_let.zig) — A value selected once belongs in a definite-assignment `let`.
- [`c_borrow.zig`](checker/c_borrow.zig) — The arguments of a call of a C function (design/c-abi.md, Calling C): a number or a C struct by value, and for a pointer parameter, what C borrows for the call.
- [`c_callbacks.zig`](checker/c_callbacks.zig) — Check C function pointer types and callbacks passed to C.
- [`c_names.zig`](checker/c_names.zig) — `c::` names (design/c-abi.md, Calling C): what a file with `import c` reaches of its package's `c.h`, through the `c_header.Table` alone (`driver/c_build.zig` reads it).
- [`c_reach.zig`](checker/c_reach.zig) — Track which checked bodies reach C so a declaration marked `#c` can be rejected if it never does.
- [`c_structs.zig`](checker/c_structs.zig) — C structs and unions (design/c-abi.md, C structs, unions and function pointers): a struct or union of a package's `c.h`, named `c::struct_timespec`, `c::union_sigval` or by its typedef, `c::div_t`, is a type of the module, made the first time it is named (see `recordType`), whose fields are C's, any word after the `.`, a reserved word included.
- [`calls.zig`](checker/calls.zig) — Calls: calls and their arguments, method calls, module paths, `std::ptr` and `std::mem`.
- [`check_cache.zig`](checker/check_cache.zig) — Development checks and image planning.
- [`concurrency.zig`](checker/concurrency.zig) — Concurrency: `lock`, `taskgroup`, `spawn`, what tasks borrow, channels.
- [`declarations.zig`](checker/declarations.zig) — Pass 1 and the body driver: imports, `Resolver`, `collect`, signatures, `main`'s and tests' parameters, `checkBody`.
- [`declared_operators.zig`](checker/declared_operators.zig) — Declarations and exact-match resolution for operators on named values.
- [`embedded.zig`](checker/embedded.zig) — A fix for passing a whole-document error up through a serde reader.
- [`expect.zig`](checker/expect.zig) — `testing::expect` of a comparison, `expect(a == b)`: a failure shows each side's value (design/tooling.md, Tests).
- [`exports.zig`](checker/exports.zig) — Check C exports: function signatures, struct fields, constants and their C names.
- [`exprs.zig`](checker/exprs.zig) — Expressions: `expr` and `exprAny`, visibility, constants and folding, uses of optionals and results.
- [`fact_index.zig`](checker/fact_index.zig) — Owning-edge order for checked occurrences.
- [`facts.zig`](checker/facts.zig) — Export checked semantic modes and the occurrence index before body scratch is reset.
- [`field_defaults.zig`](checker/field_defaults.zig) — Field defaults are checked in the declaring file for all admitted types.
- [`fingerprints.zig`](checker/fingerprints.zig) — Declaration fingerprints and body keys, computed between the two checker passes.
- [`floats.zig`](checker/floats.zig) — The float rules (design/expressions.md, Literals, operators and expressions).
- [`flow.zig`](checker/flow.zig) — Flow and narrowing: paths, notes, branches, narrowing after tests and calls, the state joined at a block's end.
- [`fn_pointers.zig`](checker/fn_pointers.zig) — C function pointers declared in Kova (design/c-abi.md, Calling C).
- [`format.zig`](checker/format.zig) — Formatting: interpolation, `format`, `debug_print`, format specs.
- [`functions.zig`](checker/functions.zig) — Function values: a function as a value, anonymous functions, callbacks.
- [`generics.zig`](checker/generics.zig) — Generics and what is compiled: `instantiate`, endless calls, attached functions, call sites, type cycles.
- [`go_forms.zig`](checker/go_forms.zig) — Go's statements of several values, which the parser reads for the checker to report.
- [`habits.zig`](checker/habits.zig) — Habits: another language's spelling, as `os.Exit(1)`, `http.get(url)` or `xs.size()`, caught where the checker finds nothing by that name and answered with what this language writes.
- [`held.zig`](checker/held.zig) — Holds: `hold try fs::Lock.open(path, io) { … }`, a value held only for its drop, with no name, through a block.
- [`helpers.zig`](checker/helpers.zig) — Shared helpers: functions three subjects or more use: facts about expressions as written, names and text.
- [`interfaces.zig`](checker/interfaces.zig) — Interfaces and constraints: signatures, conformance, `std::Equality`, `std::Order` and `std::Hash`, derived `==` and hash, fixes for an unmet constraint.
- [`iterator_captures.zig`](checker/iterator_captures.zig) — Collect free locals and their uses from a checked iterator-loop body.
- [`iterators.zig`](checker/iterators.zig) — Iterators (design/control-flow.md, Iterators): `iterator (c: C).name(params) Item in c { … yield v … }`, its declaration's rules, its `yield`s, and a call of it anywhere but after `in` of a `for`, which the loop's checks reach (`loops.zig`, `iterate`).
- [`kernel_replay.zig`](checker/kernel_replay.zig) — Zig baseline: replay the trace through the checker's own lookup and publish routines.
- [`kernel_trace.zig`](checker/kernel_trace.zig) — Storage pilot trace, from the body-checking phase of a source-only build.
- [`literal_uses.zig`](checker/literal_uses.zig) — The type a later use gives an untyped literal: `let x = 5`, `let xs = [1, 2]` and `for b in [0, 1]` have their `untyped-literal` error where nothing gives the literal a type, and the name is declared with none.
- [`loops.zig`](checker/loops.zig) — Loops: `for`, ranges, items, walks of a loop to a fixed point, `break` and `continue`.
- [`match.zig`](checker/match.zig) — Conditions and match: conditions, `if` chains, `match` and its patterns, coverage.
- [`members.zig`](checker/members.zig) — Members: strings, slices and indexing, copies, attached functions, fields, array and struct literals.
- [`moves.zig`](checker/moves.zig) — Moves and ownership: state save and restore, moving values and parts, coercion, copy fixes, moved-value errors.
- [`numeric.zig`](checker/numeric.zig) — Numeric constraints (design/expressions.md, Numeric constraints): `std::Number`, `std::Integer`, `std::Float` and `std::Signed`, which only the built-in numbers meet.
- [`operators.zig`](checker/operators.zig) — Operators and conversions: number and string conversions, operands, logic, binary operators, time arithmetic.
- [`places.zig`](checker/places.zig) — Places a function hands out (design/memory.md, Names for places): `mut V in m`, `mut ?V in m`, `?mut V in m` and `mut V!E in m`, a place inside the `mut` parameter `in` names, which the caller changes where it stands or names with a writable `let`, past the error of a `mut V!E` with `try`.
- [`pointers.zig`](checker/pointers.zig) — Raw pointers (design/memory.md, Raw pointers; design/c-abi.md, A C handle): the `std::ptr` intrinsics every source calls, each the mark of its own line; the three mistakes with an address (`ptr::of` of a buffer where its first item's address is wanted, a borrow by a raw `Ptr<T>` parameter, the address of a local returned); a handle's pointer given where what it points to may change, a change of the handle (`changes`); an `AnyPtr` where another pointer is wanted (`voidBack`); and the forms other languages write to follow a pointer, `*p`, `p.*`, `p.add(i)`, `p[i]`, `p + i`.
- [`ptr_copy.zig`](checker/ptr_copy.zig) — `ptr::copy(dst, src)` (design/memory.md, Raw pointers): a run of items copied between a slice of the program's and the memory a raw pointer points to, either way, destination first, with the count the slice's.
- [`short_decl.zig`](checker/short_decl.zig) — Go's short declaration, `x := v`, which the parser reads as the `let` or `var` it means (`ast.Local.go`), reported with what the fix writes: an assignment where the name is declared already, one value where Go's names a pair, and, once the body is checked, `var` where the name changes.
- [`slice_length.zig`](checker/slice_length.zig) — Length facts about checked slice expressions, shared by the checker and lowering.
- [`statements.zig`](checker/statements.zig) — Statements: `stmt`, discarded values, locals, assignment, `return`, `try`.
- [`std_demand.zig`](checker/std_demand.zig) — Resolve the generated code pack roots in the standard library's own declarations.
- [`std_prefix.zig`](checker/std_prefix.zig) — Checked library rows before specialization, and the effects of demanding one.
- [`std_prefix_rows.zig`](checker/std_prefix_rows.zig) — Row directories of the installed standard library.
- [`std_prefix_wire.zig`](checker/std_prefix_wire.zig) — Wire records for the closed library.
- [`tables.zig`](checker/tables.zig) — Tables: what pass 1 fills and every body reads: modules, file scopes, signatures, interfaces, constants; C names.
- [`twins.zig`](checker/twins.zig) — `#also_mut` declares a writable signature beside the written read-only one.
- [`type_args.zig`](checker/type_args.zig) — Type arguments written after a function's name (design/generics.md, Interfaces and generics): a function with a type parameter of its own that no parameter's type holds (`unheld`) is named with every one of its own, in order, called or as a value: `json::deserialize<Order>(text)`, `let read = make<Order>`, `Pair<u32, u8>.make<Order>()`.
- [`type_job.zig`](checker/type_job.zig) — A body reads the types already published and builds new ones privately.
- [`type_sizes.zig`](checker/type_sizes.zig) — Types too big to make (`type-too-big`): a value of any type takes fewer than `targets.max_size` bytes (a provisional limit).
- [`typed_locals.zig`](checker/typed_locals.zig) — Typed locals (design/tooling.md, Typed locals): a `let` or `var` shows its type after its name unless its value, after `try`, starts with exactly that type, as `User.new(…)`, `User{…}`, `List<u32>.new()`, `u16(x)`, a string or a `bool` literal.
- [`types.zig`](checker/types.zig) — Types: the store, `TypeInfo` and `Types` (instances, lists, maps, capabilities), and the names of `std`'s types the compiler knows.
- [`vectors.zig`](checker/vectors.zig) — SIMD vectors and their masks (design/expressions.md, SIMD vectors): built-in types, plain data, whose operators work lane by lane (`binary`, `opOk`), and whose comparisons give a mask, never a `bool`: a mask is tested with `.any()` or `.all()` (`condition`, `boolOperand`).
- [`views.zig`](checker/views.zig) — Views and borrows: what borrows a value, for how long, and what meets it.
- [`wire.zig`](checker/wire.zig) — The walk's marks (design/encoding.md, Marks, and the functions the compiler writes): which of a type's `serialize` and `deserialize` the compiler writes, from `#key("…")` after a field, `#value("…")` after a variant's name and `#key("…")` above an enum with fields.
- [`world.zig`](checker/world.zig) — Package keys at the boundary between declaration resolution and body checking.
- [`world_manifest.zig`](checker/world_manifest.zig) — Immutable package declaration metadata.
- [`world_tests.zig`](checker/world_tests.zig) — Controlled edits against one read-only standard library prefix.
- [`written_types.zig`](checker/written_types.zig) — Types as written: resolving a written type, its arguments and lengths; unknown and private types.

## checker/habits

- [`basics.zig`](checker/habits/basics.zig) — Basic habits: other languages' lengths, conversions, moves and swaps, stops, integer arithmetic, comparisons, and names written as a constant's or a type's.
- [`byte_order.zig`](checker/habits/byte_order.zig) — Byte-order names and the other-language spellings that lead to them.
- [`checksum.zig`](checker/habits/checksum.zig) — CRCs in Go, Python, Rust and Zig, and foreign map hashes.
- [`concurrency.zig`](checker/habits/concurrency.zig) — Concurrency habits: other languages' task groups, parallel loops, channels and mutexes.
- [`containers.zig`](checker/habits/containers.zig) — Container habits: other languages' lists, maps, sets and heaps.
- [`crypto.zig`](checker/habits/crypto.zig) — Crypto habits (design/security.md, Cryptography): a hash of bytes named where it is written, as `crypto::HashAlgorithm.Sha256.digest(b)`, which is `crypto::sha256(b)`; a keyed job called on its algorithm, as `alg.hmac(key, m)`, which is the key's, `key.hmac(alg, m)`; an HMAC tag compared with `==`, which is `key.verify_hmac(alg, m, tag)`; another language's constant-time comparison, as Go's `subtle.ConstantTimeCompare(a, b)`, which is `crypto::constant_time_equal(a, b)`; another language's hash of bytes, as Python's `hashlib.md5(b)`, Go's `sha1.Sum(b)` or a `checksum::sha1(b)`, which is `crypto::md5(b)`, `crypto::sha1(b)`; `HashAlgorithm.Md5`, an unsupported variant (`variantHabit`); and unsupported type names `crypto::Hash` and `crypto::Aead` (`renamedType`).
- [`digests.zig`](checker/habits/digests.zig) — One-shot digest instead of a streaming value used in a single straight-line block.
- [`encodings.zig`](checker/habits/encodings.zig) — Byte encodings: other languages' functions, bytes formatted as a single number, and numbers passed as a run of bytes.
- [`flags.zig`](checker/habits/flags.zig) — Command-line flags: foreign module and schema names and older parser spellings.
- [`formats.zig`](checker/habits/formats.zig) — Format habits: text made of values by another language's format string, as Rust's `format!("{} items", n)`, Go's `fmt.Sprintf("%d items", n)`, C's `sprintf(buf, "%d", n)`, Python's `"%d" % n` and `"{}".format(n)` and Zig's `std.fmt.allocPrint(a, "{d}", .{n})`, and the text of one value, as Rust's `n.to_string()`, Python's `str(n)` and Go's `strconv.Itoa(n)`.
- [`io.zig`](checker/habits/io.zig) — I/O habits: other languages' files, streams, printing, exit, randomness and capabilities; unfinished writers.
- [`locks.zig`](checker/habits/locks.zig) — Locks across processes: other languages' ways to lock a file, as C's `flock(fd, LOCK_EX)`, Go's `syscall.Flock`, Python's `fcntl.flock`, Rust's `file.lock()` and fs2's `file.try_lock_exclusive()`, and to let one go, `lock.unlock()`, each answered with `fs::Lock.open(path, io)`, held by a block, `hold try fs::Lock.open(path, io) { … }` (design/effects.md, Effects).
- [`math.zig`](checker/habits/math.zig) — Math habits: `x ** y`, a power operator other languages have and this one doesn't (design/expressions.md, `std::math`); the parser reports it, and the fix, which needs the types, is written here.
- [`net.zig`](checker/habits/net.zig) — Network habits: other languages' network and HTTP.
- [`parse_radix.zig`](checker/habits/parse_radix.zig) — Text read as an integer in a named base, not a base argument or byte decoding.
- [`paths.zig`](checker/habits/paths.zig) — Path habits: other languages' path functions, a join and an extension compared with its dot.
- [`pointers.zig`](checker/habits/pointers.zig) — Raw-pointer habits: other languages' ways to follow a pointer, take an address or copy a run, and the functions of `std::ptr` a package calls in their place (design/memory.md, Raw pointers): Rust's `p.add(i)` and `p.read()`, `ptr::addr_of(x)`, a view of the memory, `String.from_c(p)`, and Rust's `ptr::copy_nonoverlapping` and its kin (`ptr_copy.zig`).
- [`process.zig`](checker/habits/process.zig) — Process habits: other languages' ways to run a program, answered with `std::process`'s one way, a `process::Command` and its `run` (design/effects.md, Processes): Go's `exec.Command` and `cmd.Output()`, Rust's `Command::new` and `cmd.status()`, Python's `subprocess.run` and `Popen`, Node's `child_process.execSync`, C's `system` and `popen`; `LookPath` and `which` (`process::find_program`); `os.Setenv` (a child's is `command.env->put`); a success read as a flag (`out.exit == process::Exit.Exited{ code: 0 }`); `Stdio::inherit()` and `Stdin.Inherit`, `Stdout.Inherit` (this program's stream as a file); a child's stream given the null device by its path (`process::Stdin.Empty`, `Stdout.Discard`); another language's verb on a running child, `kill()` (`child.signal(std::Signal.Kill, io)`), `try_wait()`, `id()`.
- [`reductions.zig`](checker/habits/reductions.zig) — Reduction habits: other languages' sum, largest and smallest of a run of items, which are the slice's own functions here, `xs.sum()`, `xs.max()` and `xs.min()` (design/memory.md, Arrays and slices), and so a list's and an array's: Python's `sum(xs)` and `max(xs)`, `math::sum(xs)`, Rust's `xs.iter().sum()` and `xs.iter().max()`, Go's `slices.Max(xs)`, Zig's `std.mem.max(u32, xs)`.
- [`simd.zig`](checker/habits/simd.zig) — SIMD habits (design/expressions.md, SIMD vectors): a function lane by lane written as for one number, or as another language writes it.
- [`strings.zig`](checker/habits/strings.zig) — String habits: a `String`'s functions and `std::ascii`'s as other languages name them, and what they pass them (design/strings.md, What a `String` does): a byte for a part, an empty part, a position to start at, Python's `sep.join(xs)`; and a loop that pads with spaces by hand, `padLoop`.
- [`time.zig`](checker/habits/time.zig) — Time and stop habits: other languages' time, stops, signals, cancellation and deadlines.
- [`tls.zig`](checker/habits/tls.zig) — TLS habits: Go's `crypto/tls`, Rust's rustls, native-tls and openssl, Python's `ssl`.
- [`tty.zig`](checker/habits/tty.zig) — Terminal habits (design/effects.md, Terminals): other languages' ways to ask whether a stream is a terminal, answered with `f.is_tty(io)` on its `fs::FileReader` or `fs::FileWriter`: C's `isatty(fd)`, Python's `os.isatty(fd)` and `sys.stdout.isatty()`, Go's `term.IsTerminal(fd)`, Rust's `is_terminal()`, Node's `isTTY`.
- [`types.zig`](checker/habits/types.zig) — Type-name habits: other languages' type and module names, and the types near an unknown one for fixes.
- [`utf8.zig`](checker/habits/utf8.zig) — UTF-8 habits: text validation, code-point walks and stepping by byte offsets.

## core

- [`abi.zig`](core/abi.zig) — C calling conventions as data (src/design/core-lowering.md, foreign bindings): one pure placement function per convention maps a signature, each by-value record flattened to its scalar leaves, to a `Plan` that says where every byte of every argument and of the result travels.
- [`action_audit.zig`](core/action_audit.zig) — Checks that lowering consumes the checked cleanup points of one emitted body.
- [`backend_fixture.zig`](core/backend_fixture.zig) — Selection/emission witnesses from actual post-Opt graphs, after late unroll.
- [`bindings.zig`](core/bindings.zig) — Image-wide names and prototypes shared by the core code consumers.
- [`bounds.zig`](core/bounds.zig) — Small, use-site bounds for integers.
- [`build.zig`](core/build.zig) — Compile exactly the admitted image, using scratch that is reset per body.
- [`c_entry.zig`](core/c_entry.zig) — Inbound C entries of Kova functions: an `export fn`, a header callback or a function given an `export fn` type.
- [`callable.zig`](core/callable.zig) — Private prototypes for code addresses and scoped code/context pairs.
- [`capability.zig`](core/capability.zig) — Concrete task capabilities recognized at the scheduler boundary.
- [`channel.zig`](core/channel.zig) — Scalar control-plane bindings for std channels.
- [`clone.zig`](core/clone.zig) — Clone recipes borrow an evaluated value and initialize a distinct owner.
- [`code_policy.zig`](core/code_policy.zig) — Cost and copy rules shared by optimisation and native lowering.
- [`constant.zig`](core/constant.zig) — A constant folded to literals, laid out once as read-only storage with the program's extent.
- [`descriptor.zig`](core/descriptor.zig) — Typed contiguous runs.
- [`descriptor_words.zig`](core/descriptor_words.zig) — Descriptor word identity: exact reaching stores, private input copies, a short no-clobber interval at a local snapshot, and repeated reads of a word through one pointer with nothing between that can write it.
- [`display.zig`](core/display.zig) — Type-planned display bodies.
- [`drop.zig`](core/drop.zig) — Typed cleanup recipes.
- [`foreign.zig`](core/foreign.zig) — C prototypes as core lanes, from declarations: scalars as their lanes, records by value as the address of a home with their leaves (`abi.Value`), which the target's convention places at selection (`abi.zig`).
- [`fragment_cache.zig`](core/fragment_cache.zig) — Development fragments use the loader's wire format.
- [`graph.zig`](core/graph.zig) — Typed core graph.
- [`graph_receipt.zig`](core/graph_receipt.zig) — Read-only graph and demand observations.
- [`handoff.zig`](core/handoff.zig) — Entries around a `#c(blocks)` body in an image that may run on epoll workers.
- [`heap_check.zig`](core/heap_check.zig) — The checked std heap recipes reject NaN before acquiring an item or run.
- [`index.zig`](core/index.zig) — One index of a frozen core graph, shared by the verifier and the optimiser's passes: definitions, predecessors, reverse postorder and dominator intervals; `analyse` adds use counts, loop headers and closed slots.
- [`intrinsic.zig`](core/intrinsic.zig) — Compiler-supplied leaf entries.
- [`llvm.zig`](core/llvm.zig) — Print verified scalar core as LLVM IR.
- [`mir_replay.zig`](core/mir_replay.zig) — Standalone ReleaseFast baseline: replay the compiler's actual allocator.
- [`mir_tape.zig`](core/mir_tape.zig) — Portable projection of the selected MIR read by register allocation.
- [`native_body.zig`](core/native_body.zig) — The native graph-to-fragment boundary, independent of discovery and linking.
- [`occurrence.zig`](core/occurrence.zig) — Subtree cursor over owning-edge identities, including holes in instances.
- [`opt_policy.zig`](core/opt_policy.zig) — Closed optimiser settings shared by planning and the pass driver.
- [`os.zig`](core/os.zig) — Checked std::os declarations bind to C shims with scalar and address operands.
- [`parts.zig`](core/parts.zig) — A partial drop walks only the tracked paths.
- [`plan.zig`](core/plan.zig) — Read-only image closure and the scalar coverage matrix.
- [`rebuild.zig`](core/rebuild.zig) — Write a pass's output: a new graph from the input and the edits the pass decided on it.
- [`regs.zig`](core/regs.zig) — Registers as data.
- [`roots.zig`](core/roots.zig) — Typed boundary recipes for startup and test launchers.
- [`runtime.zig`](core/runtime.zig) — Core runtime calls and the scalar lanes they consume.
- [`task_emit.zig`](core/task_emit.zig) — Emit the runtime callbacks for an admitted task record.
- [`task_record.zig`](core/task_record.zig) — Typed layout and callback roles for a CPU spawn record.
- [`text.zig`](core/text.zig) — Typed text recipes: select from value types and static formatting options, then append to the destination String.
- [`translate.zig`](core/translate.zig) — Translate checked computations once.
- [`transport.zig`](core/transport.zig) — Small values in registers (src/design/core-lowering.md): in an unsanitized release image, the homes a private prototype's plan names travel as lanes.
- [`values.zig`](core/values.zig) — Realize admitted layouts and transport typed values at use sites.
- [`verifier_inputs.zig`](core/verifier_inputs.zig) — The verifier's inputs a graph-row fixture records after each pre-opt frame's graph rows, and the existing verifier run over a fixture's frames with them (`--internal-verify-graph-rows`).
- [`verify.zig`](core/verify.zig) — Verify lane definitions, control flow, and the scalar and fixed-array witnesses.
- [`walk.zig`](core/walk.zig) — Recursive value recipes.
- [`witness.zig`](core/witness.zig) — Typed interface pairs, erased receiver adapters and immutable witness tables.

## core/abi

- [`aapcs64.zig`](core/abi/aapcs64.zig) — The Arm 64-bit procedure call standard (AAPCS64), as Linux uses it, and the shared algorithm Apple's variant (`apple_arm64.zig`) sets knobs of.
- [`apple_arm64.zig`](core/abi/apple_arm64.zig) — Apple's arm64 C convention: AAPCS64 (`aapcs64.zig`) with Apple's changes.
- [`placement.zig`](core/abi/placement.zig) — Shared call placement rows, independent of the choice of convention.
- [`private.zig`](core/abi/private.zig) — The private convention of Kova-to-Kova calls on x86-64 (src/design/core-lowering.md, private role order): scalar lanes only, an integer or pointer in the next of SysV's six argument GPRs, a float in the next of `xmm0`–`xmm7`, each bank on its own, and a lane whose bank is spent in the next eight-byte stack slot.
- [`sysv.zig`](core/abi/sysv.zig) — The x86-64 System V C convention (Linux): each eightbyte of a value takes a class from the leaves in it (INTEGER, SSE, X87, MEMORY, a union's members merged), and a value goes whole into registers of its classes or whole onto the stack.
- [`table_test.zig`](core/abi/table_test.zig) — The placement functions against Clang: each table in `tables/` (written by `tools/c_abi_tables.py`, which documents the format) lists cases, a signature and where Clang passes each leaf; a case passes when its plan, spelled the same way, gives the same lines.
- [`win64.zig`](core/abi/win64.zig) — The Windows x64 C convention: argument `i` of the first four takes the slot's register, `rcx` `rdx` `r8` `r9` or, for a float, `xmm0`–`xmm3`; each later one an eight-byte stack slot above the 32 bytes the callee owns (its home for the four).

## core/opt

- [`access.zig`](core/opt/access.zig) — Call access summaries: which pointer lanes a callee only reads, whether it writes only its result home or nothing, and which frame slots no call, store or terminator can reach, so no other pointer does.
- [`combine_loads.zig`](core/opt/combine_loads.zig) — Read a word assembled from its bytes, `u64(b[0]) | (u64(b[1]) << 8) | …`, as one load once nothing between the byte reads can write or fail, and a big-endian one as that load's byte swap.
- [`forward_snapshots.zig`](core/opt/forward_snapshots.zig) — Forward a plain-data snapshot to a direct call without changing its ABI.
- [`hoist_invariants.zig`](core/opt/hoist_invariants.zig) — Hoist fixed scalar reads and their IEEE arithmetic out of a natural loop.
- [`inline.zig`](core/opt/inline.zig) — Splice a batch selected against the frozen caller.
- [`inline_test.zig`](core/opt/inline_test.zig) — Graph fixtures for splice policy and invariants that program output alone cannot distinguish from leaving the call in place.
- [`kernel_trace.zig`](core/opt/kernel_trace.zig) — Observe the inputs and outputs of selected core graph rewrites.
- [`kernel_wire.zig`](core/opt/kernel_wire.zig) — Private, little-endian fixture wire for the graph replay pilots.
- [`lanes.zig`](core/opt/lanes.zig) — Bytes of a scalar value as another scalar: a part of a wider integer read out, or written in.
- [`leading_guard.zig`](core/opt/leading_guard.zig) — A large callee's cheap entry paths.
- [`lookup_table.zig`](core/opt/lookup_table.zig) — Switch to table: a body whose every path returns constants chosen by one input key, as a `match` on an enum whose arms return literal records or scalars, reads its result from a read-only table instead.
- [`memory.zig`](core/opt/memory.zig) — The memory-value pass: a value the program keeps in memory is read from where it was last written.
- [`memory_test.zig`](core/opt/memory_test.zig) — Graph fixtures for the memory pass's table: what a write takes out of it, which a program shows only when a stale entry happens to be read.
- [`pipeline.zig`](core/opt/pipeline.zig) — The optimiser's driver: runs the passes over each body between verification and selection, alternating two arenas, and verifies the output.
- [`places.zig`](core/opt/places.zig) — Find checked items that can use a taken-edge proof on their input graph.
- [`promote.zig`](core/opt/promote.zig) — Turn closed frame cells into SSA: discover disjoint cells, place live parameters at iterated dominance frontiers, and rename along the dominator tree.
- [`select.zig`](core/opt/select.zig) — Form scalar selects from small private arms.
- [`select_test.zig`](core/opt/select_test.zig) — Select formation fixtures inspect the graph; a correct result alone cannot distinguish branchless code from a diamond left unchanged.
- [`simplify.zig`](core/opt/simplify.zig) — simplify: fold constants and identities, reuse loads along single-predecessor chains, place reads of the hash seed, resolve constant branches, thread known join tests, forward empty jumps, merge single-predecessor blocks and delete dead operations, in one walk over the input and one rebuild.
- [`snapshot_paths.zig`](core/opt/snapshot_paths.zig) — Path leaves: read a snapshot's lanes from its unchanged source, and copy only on the paths that need the copy.
- [`specialise.zig`](core/opt/specialise.zig) — Release copies for known callback or continuation code, never for context.
- [`switches.zig`](core/opt/switches.zig) — Tests of one key: a chain of equality tests of one integer against literals, however the source wrote it (an or-chain of `==`, an and-chain of `!=`, `if`/`else if`, a small `match`), becomes a `switch` where `G.Switch.plan` dispatches its keys better than the chain does (src/design/optimiser.md, "Tests of one key").
- [`unroll.zig`](core/opt/unroll.zig) — Unroll a small counted loop that checks (src/design/optimiser.md, "Unrolled checked loops"): `factor` iterations a pass behind one test of the trip count, then the loop as written for the rest.
- [`variant.zig`](core/opt/variant.zig) — Compact image-owned copies of final graphs, never their build arenas or indexes.

## driver

- [`add.zig`](driver/add.zig) — Add or inspect a dependency of the nearest package.
- [`backend_test.zig`](driver/backend_test.zig) — Tests that span optimisation, native lowering and file linking.
- [`build_outputs.zig`](driver/build_outputs.zig) — Private build products and their publication in the destination directory.
- [`c_build.zig`](driver/c_build.zig) — Read C headers and build C objects and support code for system linking.
- [`cli.zig`](driver/cli.zig) — The public command-line grammar.
- [`core_fixture.zig`](driver/core_fixture.zig) — Replay planning, verified lowering and native emission from checked rows.
- [`core_oracle.zig`](driver/core_oracle.zig) — Internal compiler probe: print core, ask Clang for an object, and pass its code to the same startup, runtime and link machinery as native core.
- [`diagnose.zig`](driver/diagnose.zig) — Format, parse and check packages.
- [`doc.zig`](driver/doc.zig) — `kova doc`: exact lookup, search, and export of topics and package APIs.
- [`doc_search.zig`](driver/doc_search.zig) — Ranked documentation search: a build-time inverted index and a local package supplement.
- [`doc_topics.zig`](driver/doc_topics.zig) — Embedded Markdown topics (`docs/*.md`): frontmatter, section parsing, slugs, and lookup.
- [`elf_keep.zig`](driver/elf_keep.zig) — Makes each symbol an ELF relocatable object defines local, but those a library exports, in kova itself, with no binutils tool: the one member of a library's `.a` (`library.zig`), where `ld -r` keeps every global, hidden or not, and a program that links two libraries, or defines a name a library's C does, would see each twice.
- [`fixes.zig`](driver/fixes.zig) — Apply diagnostic edits and recheck them in isolation.
- [`fixture_rows.zig`](driver/fixture_rows.zig) — Framing for inputs that carry checker rows.
- [`fragment_cache_test.zig`](driver/fragment_cache_test.zig) — Check that the fragment loader borrows its bytes from the package store.
- [`fragment_hashes.zig`](driver/fragment_hashes.zig) — Fragment cache keys and result hashes, in the image builder's scope.
- [`front_fixture.zig`](driver/front_fixture.zig) — Snapshot the actual inputs to the package checker, including parsed/deferred declarations.
- [`init.zig`](driver/init.zig) — Make a package in place, keeping any loose sources and publishing the manifest last.
- [`iterator_captures_test.zig`](driver/iterator_captures_test.zig) — Check the capture list after checking a package that can reach the standard library.
- [`library.zig`](driver/library.zig) — Write native C libraries and their public headers.
- [`link_fixture.zig`](driver/link_fixture.zig) — The written linker consumes neutral fragments and its actual runtime inputs.
- [`link_report.zig`](driver/link_report.zig) — Explain missing C inputs and linker failures.
- [`native_build.zig`](driver/native_build.zig) — Build, link and launch native executables.
- [`package_io.zig`](driver/package_io.zig) — Read package sources and replace source files and build products whole.
- [`plan_receipt.zig`](driver/plan_receipt.zig) — Record a plan in an active graph receipt, in discovery order.
- [`planning.zig`](driver/planning.zig) — Provide checked summaries and optional read observation to the image planner.
- [`programs.zig`](driver/programs.zig) — Run one program or stage and publish the whole target's build outputs.
- [`route.zig`](driver/route.zig) — Builds, links and runs a whole image.
- [`run_tests.zig`](driver/run_tests.zig) — Run native tests and report verdicts, including expected panics.
- [`spans.zig`](driver/spans.zig) — A package file's declaration-only parse.
- [`specialise_test.zig`](driver/specialise_test.zig) — Structural checks for copy admission, recursive routing and late splices.
- [`std_pack.zig`](driver/std_pack.zig) — Compile embedded std and encode a pack for one native development image form.
- [`std_units.zig`](driver/std_units.zig) — Embed std sources and load the modules reached by a build.
- [`system_fixture.zig`](driver/system_fixture.zig) — The system C link: kova's relocatable object, then the system C driver's link of it with the runtime, the program's C and `std`'s C.
- [`target.zig`](driver/target.zig) — Resolve a command's path before reading any sources.
- [`test_cache.zig`](driver/test_cache.zig) — A pass cache, not a build cache.
- [`test_reach.zig`](driver/test_reach.zig) — What an in-memory test's helper is sent: the fragments its entry reaches through the named references the loader binds (`native/load.zig`), data relocations included, and nothing else.
- [`test_replay.zig`](driver/test_replay.zig) — Render a test invocation for replay in a POSIX shell.
- [`test_selection.zig`](driver/test_selection.zig) — Discover test names without checking their bodies, and select the inputs of a partial test build.
- [`warm_fixture.zig`](driver/warm_fixture.zig) — A summary miss in the fragment store takes the same private materializer in a replay as in a build.

## host

- [`c_include_trace.zig`](host/c_include_trace.zig) — Observe the real driver's file lookups on cold builds.
- [`case_group.zig`](host/case_group.zig) — Case containment.
- [`clock.zig`](host/clock.zig) — The host's clocks where no `Io` reaches: a monotonic time and CPU times, in the units their readers keep.
- [`crash_note.zig`](host/crash_note.zig) — Where a process this one started crashed, on macOS: the signal and the hardware exception that raised it, if any (a `brk`, a bad access, an illegal instruction), its address and the return addresses of its frames, each named by its image and nearest symbol.
- [`files.zig`](host/files.zig) — Host file operations: mappings, in-memory files and executable lookup.
- [`fresh_stack.zig`](host/fresh_stack.zig) — A fresh stack for a recursion as deep as the program writes it.
- [`hosted.zig`](host/hosted.zig) — Hosted publication and launch: an image loaded in memory on the machine `kova` runs on.
- [`launch.zig`](host/launch.zig) — CLI launch state, captured before the compiler starts its threaded I/O, on Linux and macOS.
- [`lifeline.zig`](host/lifeline.zig) — A child that dies with the process that started it, even one killed by SIGKILL: a test `kova test` starts, in memory or from a written file (`launch.fileArgs`), and a written program the case runner's supervisor starts.
- [`process.zig`](host/process.zig) — The process `kova` and its case runner are: its id, limits, session and signals, on Linux.
- [`pty.zig`](host/pty.zig) — A pseudo-terminal on Linux and macOS: the side the case runner holds (the master), typing into it, reading what it shows and its mode.
- [`target.zig`](host/target.zig) — The machine `kova` runs on: its `Target`, its C library, and the facts host code branches on.
- [`temp.zig`](host/temp.zig) — A temporary directory that is deleted however the process ends, short of SIGKILL, and the child processes that run while it exists: `kova` (`main.zig`) and the case runner (`cases.zig`) use both.

## host/platform

- [`darwin.zig`](host/platform/darwin.zig) — macOS executable mappings and the helper's launch.
- [`helper.zig`](host/platform/helper.zig) — Early entry point after exec.
- [`linux.zig`](host/platform/linux.zig) — Linux executable mappings.
- [`runtime.zig`](host/platform/runtime.zig) — Hosted resolver, beside GNU's C library on Linux or `libSystem` on macOS.
- [`test_fork.zig`](host/platform/test_fork.zig) — A run's in-memory tests, each forked from one helper that loaded and bound their code once (src/design/build.md, "In memory"), so a test costs a `fork`, not an exec, a dynamic load and a bind of its own.

## image

- [`elf_names.zig`](image/elf_names.zig) — Readable ELF display names, independent of native binding keys.
- [`image.zig`](image/image.zig) — Linker input: a set of relocatable fragments and an entry symbol.
- [`symbols.zig`](image/symbols.zig) — Linker names of runtime entries, written tests and foreign functions, outside the image.
- [`wire.zig`](image/wire.zig) — Private, single-launch protocol between two invocations of the same kova.

## mir

- [`allocate.zig`](mir/allocate.zig) — Register allocation of selected instructions.
- [`arm64_env.zig`](mir/arm64_env.zig) — The arm64 register environment and selection rules.
- [`assign.zig`](mir/assign.zig) — Full allocation's global registers: a value that crosses blocks keeps one register for its whole life, or none and its slot.
- [`block_order.zig`](mir/block_order.zig) — The order release selection lays a body's blocks out in, which is the emission order, for every target.
- [`emit.zig`](mir/emit.zig) — Lay out x86-64 frames and encode machine instructions and allocation edits.
- [`emit_arm64.zig`](mir/emit_arm64.zig) — Lay out arm64 frames and encode the selected instructions and allocation edits: the arm64 back end, for bodies of integer, pointer and scalar float values that may call C and the runtime, which the image links; a development body gets its PC-table row (`pc_table.zig`).
- [`frame.zig`](mir/frame.zig) — Physical stack homes.
- [`jump_table.zig`](mir/jump_table.zig) — Reserve fragment-local read-only words and fill their code deltas after layout.
- [`liveness.zig`](mir/liveness.zig) — Control flow and liveness of selected instructions.
- [`mir.zig`](mir/mir.zig) — Immutable selected instructions.
- [`pc_table.zig`](mir/pc_table.zig) — A body's row of the development PC table (`struct kova_pc_func` in `runtime/core/trace.h`), the same on every target: the calls it makes, each return offset with its line, and under the checking heap its raw-pointer accesses, each start offset with its line, gathered while encoding, then written beside the code as the fragment's third section.
- [`spill_report.zig`](mir/spill_report.zig) — Opt-in metadata for counting the selected instructions of each emitted body.
- [`x86_64_env.zig`](mir/x86_64_env.zig) — The x86-64 register environment: numbers 0–15 are the general registers in encoding order, 16–31 `xmm0`–`xmm15`, and 32 the x87 stack, which no value lives in but a call may leave changed.

## native

- [`ar.zig`](native/ar.zig) — An archive's symbol index, for the static linker: GNU's (`/`, big-endian offsets, ELF members), as the pinned Linux bundles are written, or BSD's (`__.SYMDEF`, little-endian, Mach-O members), as `ranlib` and Zig's archiver write them for macOS.
- [`elf.zig`](native/elf.zig) — Static Linux ELF writer, for x86-64 and arm64.
- [`elf_object.zig`](native/elf_object.zig) — Reader for the ELF64 little-endian x86-64 and arm64 relocatable files in the pinned bundles.
- [`elf_relocatable.zig`](native/elf_relocatable.zig) — Linux ET_REL writer for selected code, x86-64 or arm64, not a linker.
- [`elf_written.zig`](native/elf_written.zig) — Tells a `kova build` executable's link: written by `elf.zig` (static musl) or glibc-linked.
- [`load.zig`](native/load.zig) — In-memory layout and binding.
- [`machine.zig`](native/machine.zig) — What a native image is built for: a `Target` and the C library it links.
- [`macho.zig`](native/macho.zig) — Mach-O executable writer for arm64 macOS: what Kova's linker writes for a pure program, as `elf.zig` writes a static Linux one, from the same layout (`static_layout.zig`).
- [`macho_object.zig`](native/macho_object.zig) — Reader for the arm64 Mach-O relocatable files (`MH_OBJECT`) in a macOS install's archives, as Zig's Clang writes them: file-format numbers stop here, and the binder sees Objects.
- [`macho_relocatable.zig`](native/macho_relocatable.zig) — Mach-O relocatable object (`MH_OBJECT`) writer for selected arm64 code, not a linker: Apple's `ld` links it with the runtime's and `std`'s archives and `libSystem`.
- [`merge_strings.zig`](native/merge_strings.zig) — Liveness and offset translation for a read-only sequence of terminated strings.
- [`placement_receipt.zig`](native/placement_receipt.zig) — Observe-only rows of a written link before its writer: each binding's archive pulls, then where every section lands and what every fixup binds.
- [`report.zig`](native/report.zig) — Native build declines and program fault reporting for cases.
- [`runtime_index.zig`](native/runtime_index.zig) — The static link specialized to the installed runtime's first archive member.
- [`static_bind.zig`](native/static_bind.zig) — Static file binding, with no object-format records or process addresses.
- [`static_closure.zig`](native/static_closure.zig) — The runtime's part of a written executable, bound once per set of names: the start file and the archive members a program pulls in, each cut to the sections a link of it can keep.
- [`static_input.zig`](native/static_input.zig) — File-link metadata alongside a neutral fragment.
- [`static_layout.zig`](native/static_layout.zig) — The static linker every file writer shares: which sections a bound image keeps, where each lands, and the bytes of each segment with every fixup applied.
- [`static_link.zig`](native/static_link.zig) — The installed inputs of an executable Kova's linker writes: on Linux the private static musl bundle, on macOS the runtime's and `std`'s archives, which `libSystem` completes.
- [`writer.zig`](native/writer.zig) — Select the written image builder for a machine.

## native/arm64

- [`encode.zig`](native/arm64/encode.zig) — arm64 (A64) instruction words: each instruction is one little-endian 4-byte word.
- [`relocate.zig`](native/arm64/relocate.zig) — arm64 relocation vocabulary and its encoding in a written executable: the ELF `R_AARCH64_*` fields generated code, its entry, musl, compiler-rt and the runtime's archives use.

## native/link_tests

- [`differential.py`](native/link_tests/differential.py)
- [`driver.zig`](native/link_tests/driver.zig) — Test-only file linker for the pinned ELF/ar inputs.

## native/x86_64

- [`encode.zig`](native/x86_64/encode.zig) — x86-64 instruction bytes for native selection.
- [`relocate.zig`](native/x86_64/relocate.zig) — x86-64 relocation vocabulary and in-memory encoding.
- [`sysv.zig`](native/x86_64/sysv.zig) — SysV x86-64 frame entry and exit: argument registers, stack alignment, and the probes that keep a large frame from skipping a guard page.

## parser

- [`binary.zig`](parser/binary.zig) — Parse expression precedence from defaults and logic through arithmetic.
- [`concurrency.zig`](parser/concurrency.zig) — Parse task groups, spawn, lock and hold.
- [`declarations.zig`](parser/declarations.zig) — Parse imports, named declarations, function signatures and tests.
- [`functions.zig`](parser/functions.zig) — Parse anonymous and nested functions.
- [`literals.zig`](parser/literals.zig) — Classify literal expressions and infer type spellings for diagnostic edits.
- [`loop_habits.zig`](parser/loop_habits.zig) — Repairs for semicolon headers and Rust's range `.step_by()`.
- [`loops.zig`](parser/loops.zig) — Parse loops, ranges and iteration headers.
- [`marks.zig`](parser/marks.zig) — Read declaration and member marks, their arguments, and export prefixes.
- [`names.zig`](parser/names.zig) — Classify written names for syntax and checker diagnostics.
- [`postfix.zig`](parser/postfix.zig) — Parse calls, member access, indexing and type arguments on calls.
- [`primary.zig`](parser/primary.zig) — Parse expression atoms, including aggregate and numeric literals.
- [`recovery.zig`](parser/recovery.zig) — Diagnose foreign syntax and read through it to avoid cascading errors.
- [`statements.zig`](parser/statements.zig) — Parse blocks, bindings, assignments and control flow other than loops.
- [`strings.zig`](parser/strings.zig) — Read string and character literals, interpolation and format specs.
- [`types.zig`](parser/types.zig) — Parse written types, including generic arguments, raw pointers and function types.
- [`unary.zig`](parser/unary.zig) — Parse unary operators and their operands.
