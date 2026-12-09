# Zig 0.17.1 notes

Notes on the pinned Zig toolchain. For the installed standard library source, see `std_dir` in `zig env`.

## `main` and arguments

- The signature is `pub fn main(init: std.process.Init) !void`. `init` gives `io`, `gpa`, `arena` and `environ_map`.
- Arguments come from `init.minimal.args.toSlice(arena)`.
- `main` may return `void`, `!void`, `u8` or `!u8`, and the `u8` is the exit status. Return it rather than call `std.process.exit`, which ends the process at once and skips every pending `defer`, such as one that deletes a temporary directory (`cases.zig`).
- On Linux and macOS, take `std.process.Init.Minimal` to enter before `Io.Threaded.init` installs SIGPIPE and SIGIO handlers. Its init options do not disable them. `kova` snapshots launch state first and initializes its own `Threaded`; its re-exec helpers never initialize one.
- `Io.Threaded` caches a non-CLOEXEC `/dev/null` when a spawn discards a stream. User launch helpers close all descriptors outside the startup allowlist, not just that one (`launch.zig`).

## Output

- `var w: Io.File.Writer = .initStreaming(.stdout(), io, &buf)`, write through `&w.interface`, and flush at the end. Not `.init`: its mode is positional, writing at offsets counted from 0 (`pwrite`), so with stdout a file the shell opened for a group, `{ echo a; kova check .; echo b; } > log`, it overwrites `a` and `b` overwrites it; and with `2>&1`, stdout and stderr overwrite each other. Streaming writes at the file's shared offset; a pipe or a terminal works either way.

## Files

Every call takes `io`.

- `std.fs.path.relative` on Linux can panic if the result needs more space than its two resolved inputs, for example when `..` components outgrow a chain of short directory names. For canonical directories, see `relativeDir` in `deps.zig`.
- `Io.Dir.cwd().openDir(io, path, .{ .iterate = true })`, then `.iterate().next(io)`.
- `readFileAlloc(io, name, gpa, .unlimited)`. It reads positionally, up to the size `stat` gives, so a file of `/proc`, whose size is 0, reads as empty: open it and read `f.readerStreaming(io, &.{})`'s `interface.allocRemaining(gpa, limit)` (`src/cases/case_files.zig`, `cpuinfo`).
- `writeFile(io, .{ .sub_path = …, .data = … })`.
- `createDir(io, path, .default_dir)` and `deleteTree(io, path)`; `createDirPath(io, path)` makes the parents too.
- `dir.rename(old, other_dir, new, io)`: a directory renamed onto a directory that isn't empty is `error.DirNotEmpty`; `PathAlreadyExists` isn't in its error set, and naming it there doesn't compile (`deps.zig`, two fetches of one package at once).
- A tree: `var w = try dir.walk(gpa); defer w.deinit(); while (try w.next(io)) |e|`, with `e.path` from `dir` and `e.kind`; `dir` is opened with `.iterate = true`. `e.path` is invalid after the next call: copy it.
- `std.os.linux.STATX_ATTR` puts several flags at the wrong bit positions: `.VERITY` reads `0x800` (the kernel's `ENCRYPTED` bit), not `0x100000`. Until the next Zig upgrade, bitcast `Statx.attributes` and `Statx.attributes_mask` to `u64` and test against the Linux UAPI masks in `<linux/stat.h>` instead of reading the packed fields.
- `std.os.linux.AUDIT.ARCH` doesn't compile once referenced (`elf.EM` has no `FRV`), `.current` included: write the `AUDIT_ARCH_*` values of `<linux/audit.h>` (`host/c_include_trace.zig`). `std.os.linux.SYS` is an exhaustive enum per architecture: turn a number a tracee passes into one with `std.enums.fromInt`, never `@fromBackingInt`, which is illegal behaviour on a number the table lacks.
- BLAKE3: `var h: std.crypto.hash.Blake3 = .init(.{}); h.update(bytes); h.final(&out)`, `out` a `[32]u8`; `{x}` on `&out` writes it in lowercase hex.

## Other `std`

- Randomness is `io.random(&buf)`.
- `std.ArrayList(T)` is unmanaged: start from `.empty` and call `append(gpa, x)`. An `ArrayList(u8)` also has `print(gpa, fmt, args)`.
- Text built in memory: `var a: Io.Writer.Allocating = .init(arena)`, write through `&a.writer`, read `a.written()`.
- Text written nowhere: `var d: Io.Writer.Discarding = .init(&buf)`, write through `&d.writer`.
- `std.meta.eql(a, b)` compares structs, optionals and tagged unions field by field, but a slice only by `ptr` and `len`, so a struct holding a slice of text needs its own comparison.
- On an `Io.Writer`, `splatByteAll(' ', n)` writes a byte `n` times. A width from a run-time value is `{d: >[1]}`, which takes the width from argument 1.

- `std.fmt.parseFloat(T, s)` rounds to the nearest `T` (parse an `f32` as `f32`, not through `f64`, or it rounds twice), gives an infinity past the largest value and zero below the smallest, and also accepts `_` between digits and hex floats (`0x1p3`). Check the syntax before calling it.
- `{e}` on a float writes the shortest decimal that reads back as the same value of its own type: `1.5e0`, and `1e-1` for an `f32` 0.1. `{d}` and `{}` write every digit out, so `1e300` takes 301 bytes.
- `std.heap.ArenaAllocator`'s allocator is threadsafe when its child is, `init.arena`'s included, so concurrent tasks may allocate from one; its `deinit` and `reset` are not. Its price is an atomic add, often a compare-exchange too, per allocation. `kova`'s command arena is `src/scratch_arena.zig` instead, which takes neither and has one user: tasks that run at once allocate from it through `thread_owner.Shared`, and a Debug or ReleaseSafe `kova` panics at a use from any other thread (`objects.zig`, `Objects.objects`).
- An `ArenaAllocator` over `std.heap.page_allocator` maps fresh pages for each of its pieces (the first a few hundred bytes, each next 1.5× larger), faults every page in and unmaps them at `deinit`: thousands of short-lived arenas cost more in the kernel than their work. Back a short-lived arena or table with `arena_backing.allocator`, the C heap, which reuses what was freed (`src/arena_backing.zig`).
- A worker pool that reports in order: `var group: Io.Group = .init`, `group.concurrent(io, work, args)` once per worker, each taking the next job from an atomic counter, and an `Io.Event` per job (`.unset`, `set(io)` when done) that the caller `wait(io)`s in the jobs' order (`src/cases/pool.zig`, `Pool.run`). `group.async` in place of `concurrent` can't fail: with no thread free it runs the worker inline (`objects.zig`, `Objects.objects`).
- A function's inferred error set, to store its results in a slice: `@typeInfo(@typeInfo(@TypeOf(f)).@"fn".return_type.?).error_union.error_set` (`objects.zig`, `Objects.Error`).
- An error set's names: `@typeInfo(E).error_set.error_names`, null for `anyerror` (`fresh_stack.returnsOom`).
- A thread's real stack bounds, the main thread's from `ulimit -s`: `pthread_getattr_np` then `pthread_attr_getstack`, declared `extern "c"` by hand; `std.c` has neither (`fresh_stack.firstFloor`).
- `std.process.executablePathAlloc(io, arena)` is the running binary's path, to run it again as a child.

## The language

- Two functions that call each other can't both have an inferred error set (`!T`): the compiler reports a "dependency loop". Name the set, as in `error{ OutOfMemory, Mismatch }!T`.
- `_ = x;` on a value that is used elsewhere is a compile error ("pointless discard").
- Array repetition `[_]bool{false} ** 3` is gone: it fails as "binary operator '*' has whitespace on one side, but not the other". Write `var seen: [3]bool = @splat(false);`.
- A parameter or local can't have the name of a declaration in the enclosing struct, such as a method: `fn args(...)` beside a parameter `args: anytype` is "shadows declaration".
- An enum with a `_` prong, as in `enum(u32) { a, b, _ }`, holds values past the named ones (`checked.Type` numbers the structs that way) and still compares with `==`. A `switch` on it needs an `else` or `_` prong, and `@tagName` of an unnamed value is illegal behaviour, so every name goes through a function that knows the unnamed ones.
- `std.meta.Int` is gone: an integer type of `n` bits is `@Int(.unsigned, n)`. A packed struct's bits, as to compare two whose width differs by host (`termios` flags are 32 bits on Linux, 64 on macOS), are `@as(@Int(.unsigned, @bitSizeOf(T)), @bitCast(x))` (`host/pty.zig`).
- An enum's integer is `@backingInt(e)`, and `@fromBackingInt(n)` makes one. `zig fmt` rewrites the older `@intFromEnum(e)` to the first and `@enumFromInt(n)` to `@fromBackingInt(@intCast(n))`.
- A file-level declaration and a nested one of the same name clash where both are in scope: a top-level `pub const Header` beside `For.Header` makes `header: Header` inside `For` an "ambiguous reference". Give the top-level one another name (`ast.FnHeader`).
- Assigning a tagged union a new payload made from its old one, as `x.kind = .{ .moved = x.kind.local }`, panics with "access of union field 'local' while field 'moved' is active": the result is written in place, tag first, before the old payload is read. Read it into a `const` first.
- `@FieldType(T, "name")` is the type of a field, such as an anonymous `union(enum)` declared inline in a struct, so a variable of it can be declared without naming the union.
- `@typeInfo` of a struct or a union has no `.fields`: it gives `field_names` and `field_types`, two slices of one length (an enum's: `field_names` and `field_values`), as `inline for (info.field_names, info.field_types) |name, F|` (`format.sameParts`); `@FieldType(T, name)` for one field. Code written from older Zig's `inline for (info.fields) |f|` doesn't compile.
- `x catch unreachable` compiles where `x` is an `error{}!void`, so one generic body serves a visitor that returns `void` and one that returns an error union (`ast.walk`).
- A generic's return type from a method of its type argument: `@typeInfo(@TypeOf(S.expr)).@"fn".return_type.?` (`ast.Walked`).
- A value is printed with `{f}`, which calls `pub fn format(v: T, w: *std.Io.Writer) std.Io.Writer.Error!void`. A small struct with such a `format` can write a diagnostic location with no allocation.
- A `switch` prong over several fields of a tagged union captures their payloads, of different types, only with `inline`: `inline .@"struct", .@"enum" => |d| d.implements`. Fields whose payloads have one type need no `inline`: `.payload, .error_of => |inner|`.
- An immutable slice grows by a new one: `std.mem.concat(arena, T, &.{ old, &.{x} })`.
- `std.AutoHashMapUnmanaged(K, V)` starts from `.empty`, with `put(gpa, k, v)` and `get(k)`; a pointer works as the key (`c.views.within`, `checker/views.zig`, is keyed by `*const ast.Expr`).
- `std.bit_set.IntegerBitSet(n)` starts from `.empty` too, with `set(i)`, `isSet(i)` and `setUnion`, for a set of indexes known only at run time (`ModuleSet`, `checker/tables.zig`).
- `a orelse b` with `b` an optional too is an optional: the first of two checks that may find nothing, as `try f() orelse try g()` (`package.walk`, a module directory's name).
- `std.ascii.findIgnoreCase(haystack, needle)` finds text in any case; there is no `indexOfIgnoreCase`.
- `std.mem.replaceOwned(u8, arena, s, "/", "::")` gives a copy of `s` with each `/` replaced.
- There is no `allocator.dupeZ`: a copy that ends in a 0, as a `[:0]const u8` argument wants, is `allocator.dupeSentinel(u8, s, 0)`.
- Every Zig file outside `vendor/` is kept as `zig fmt` writes it, and `fast` checks the whole tree: run `zig fmt` on the files you change. It joins a call split over lines into one line unless the last argument ends in a comma.
- `std.EnumSet(E)` starts from `.empty` (no `initEmpty()`), with `insert`, `contains` and `setUnion`; `std.EnumArray(E, V)` from `.initFill(v)`, with `get` and `set`. `std.enums.values(E)` lists an enum's values for a loop (`StdIface`, `checker/interfaces.zig`).
- In `for (xs) |x| if (c) break else return y;` the `else` belongs to the `if`, not the `for`: the loop returns at the first `x` that fails `c`. Brace the body to give the loop its `else`: `const found = for (xs) |x| { if (c) break true; } else false;`.
- `if (a) if (b) |x| { … };` ends in `;`, and `if (b) |x| { … }` alone doesn't: the `;` after it is "expected statement, found ';'".
- `list.items` moves when `append` grows the list, so a slice or a pointer into it read before a call that may append is stale after it (`checker/types.zig`). Read `list.items[i]` again after such a call, and assign through a `const` first, `const v = try f(); list.items[i].x = v;`: in `list.items[i].x = try f()` the place is worked out before `f` runs.
- `x.owner == s`, with `x.owner` a `?u32` and `s` the `usize` counter of `for (0..n) |s|`, is "expected type '?usize', found '?u32'". Cast the counter first: `const s: u32 = @intCast(k);`.
- A capture or a local can't take the name of a function parameter, nor of a method of the enclosing struct (`text` in `Checker`, `size` in `Types`), nor of a function of the file (`leaves` in `checker/match.zig`): "shadows declaration". Nor the name of a capture of an enclosing `if` or `for`, as `|s|` inside `if (…) |s|`: "capture 's' shadows capture from outer scope".
- A struct's method can live in another file: `pub fn f(c: *Checker, …)` there, and inside `Checker` the alias `pub const f = @import("checker/x.zig").f;` keeps `c.f()` working. The other file imports the struct back, `@import("../checker.zig").Checker`: circular imports work. `usingnamespace` is gone.
- A declaration another file reaches needs `pub`, through `c.f()` too ("'f' is not marked 'pub'"); so does one of a `struct` declared in a function body and passed to a generic of another file, whose body calls it (`Written(Names)` in `checker/written_types.zig` calls `names.length`).
- A struct's fields come before or after all its declarations, not between them: a `const` between two fields is "declarations are not allowed between container fields".
- The fields of an argument tuple are evaluated left to right: in `f(.{ state.count, state.advance() })` the count is read before `advance` changes it. Call `advance` into a `const` first if `f` needs the new count.
- A format string is comptime: `c.print(if (neg) "`-({d})`" else "`-{d}`", .{x})` is "unable to evaluate comptime expression". Choose between two calls instead: `if (neg) try c.print("…", .{x}) else try c.print("…", .{x})`.
- A field every payload of a tagged union has, as `public` of each `ast.Decl` but `test`, is read with `switch (d) { .@"test" => …, inline else => |x| x.public }`; the same field of a second value of the union, known to have the same tag, with `inline else => |x, tag| @field(y, @tagName(tag)).public` (`format.sameParts`).
- `break` inside a `for` nested in another leaves the inner one. To give the outer loop's value, label it: `const x = found: for (a) |m| { for (b) |f| if (…) { break :found v; }; } else d;`.
- A struct in memory from `alloc` gets no field defaults: setting its fields one by one leaves the rest undefined, as `unit.src = src` left `checker.Unit.c` garbage, not null. Write the whole value, `unit.* = .{ .src = src, .file = undefined }`, so the defaults apply (`driver/package_io.zig`, `readUnits`).
- A `comptime` loop over every file of `std` (`driver/std_units.zig`, `std_files`) runs past the default 1000 backward branches once it calls `std.mem` functions per name: `@setEvalBranchQuota(100_000)` at the top of the block.

## Unit tests

- A file's `test` blocks run only if the test build analyses that file. `main` isn't analysed in a test build, so a file reached only from `main`'s code (here `checker.zig`) has its tests skipped silently. List every file in the root's `test { _ = @import("x.zig"); }`, and each file a listed one imports in its own (`checker.zig` lists `checker/`, and `main.zig` lists the driver files with tests). Use `zig build test` for the generated options and embedded runtime dependencies.
- A `test` inside a struct runs only if the test build analyses the struct: `test { if (@import("test_options").slow) _ = slow_tests; }` leaves a file's `slow_tests` out of `zig build test` (`build.zig`). A test filter (`addTest`'s `.filters`) matches the whole name, `objects.slow_tests.test.<name>` or `objects.slow_tests.decltest.Objects`; an unnamed `test { }` block runs whatever the filter.
- Analysis is lazy per function too: a function that no test reaches isn't compiled by `zig build test`, even in a listed file. Most of the checker is reached only from `main`, so a compile error there (such as a "dependency loop" between two methods with inferred error sets) shows only in `zig build`. Run both.

## Child processes

- On Linux, `start.zig` raises the soft `RLIMIT_STACK` before `main` to `PT_GNU_STACK.p_memsz` (16 MiB by default), capped by the hard limit. Children inherit the result. Set the executable artifact's `stack_size = 0` to emit a zero `p_memsz` and skip the raise (`build.zig`).

- `std.process.run(gpa, io, .{ .argv = …, .cwd = .{ .dir = d } })` returns `term` (`.exited` or `.signal`), `stdout` and `stderr`.
- A relative `argv[0]` fails with `FileNotFound` once `cwd` changes. Make it absolute first with `realPathFileAlloc`.
- `std.process.spawn(io, .{ .argv = … })` inherits the three standard streams; `child.wait(io)` gives the `Term`. `.exe = .{ .path = dir }` runs `argv[0]` as a path relative to `dir`, so the child sees an `argv[0]` of your choosing, not the path it was found at (`kova run`).
- `std.process.run` and `spawn` take `.environ_map`, which replaces the child's environment: to add a variable, `clone(gpa)` the parent's map, then `put(name, value)` (`src/cases/case_files.zig`, `caseEnv`).
- A child's stdout given a file of the parent's: `.stdout = .{ .file = f }`. Closing its pipe early, as `| head` does: take `child.stdout.?`, set the field to null, since `wait` closes the pipes it still holds, read with `f.readerStreaming(io, &buf)` and `r.interface.takeDelimiterInclusive('\n')`, then `f.close(io)` (`temp.run`). With one pipe read at a time, a child that fills the other first would block.

- A child that may hang, ended at a deadline: `var f = try io.concurrent(stopAt, .{ io, deadline, pid })`, where `stopAt` waits with `deadline.wait(io)` (an `Io.Clock.Timestamp`, `.fromNow(io, .{ .raw = .fromSeconds(n), .clock = .awake })`) and kills; after `child.wait`, `f.cancel(io)` gives its result, and makes the wait return `error.Canceled` if it hasn't passed (`temp.run`'s `deadline`).
- `prctl(PR.SET_PDEATHSIG, sig)` in a child, as `std.os.linux.prctl(@backingInt(std.os.linux.PR.SET_PDEATHSIG), @backingInt(std.posix.SIG.TERM), 0, 0, 0)`, sends `sig` when the thread that started the child ends, not its process: start it from a thread that waits for it (`src/cases/pool.zig`, `runOne`).

## The build system

- `build.zig.zon` needs a real fingerprint. `zig build` prints one to use.
- `addDirectoryArg(b.path("tests/cases"))` passes the case directory to the runner.
- Set `has_side_effects = true` on a run step that must rerun every time, such as the `cases` step.
- The optimize mode is `std.lang.Optimize`, whose values are `.debug`, `.safe`, `.fast` and `.small`: `optimize == .Debug` is "no field named 'Debug'" (`Debug` is a deprecated declaration, not a value). A module takes its own, as `.optimize = if (optimize == .debug) .safe else optimize`, which a Debug build of the rest keeps (Aro, `build.zig`).
- `@embedFile` reaches only files under the directory of its module's root file: Aro's builtin headers are embedded by `vendor/aro/builtin_headers.zig`, a module of its own, which `kova` imports.
- To embed a non-Zig file generated by the build or outside the module root, pass its `LazyPath` as `.root_source_file` to `module.addAnonymousImport("name", …)` and use `@embedFile("name")`. `addLibrary` with `.linkage = .dynamic` and a module's `addCSourceFile(s)` builds C/assembly with Zig's Clang; `getEmittedBin()` is a `LazyPath` that an install step can consume directly.
- `zig build` caches the configure (running `build.zig`'s `build`), keyed on `build.zig`'s text, the options and the inputs `build` names: `b.dependOnFileContents`, `b.dependOnDirectoryContents` (entry names, not recursive: one call per directory) and their `Metadata` siblings. Anything else `build` reads (a directory walked, an environment variable) goes stale; `touch build.zig` doesn't help. A `Run` step's `setEnvironmentVariable` copies the whole environment at the configure, so a cached one runs the step with the `PATH` and `$CC` of the run that configured it. `b.graph.poisonCache()` reruns it every time (`zig build --cache-poison` once). `stdFiles` names each directory under `lib/std`.
