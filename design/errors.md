# Errors, absence and panics

Part of the [design brief](README.md). Related: [Control flow and forms](control-flow.md) (the canonical forms with `try`), [Memory](memory.md) (moves, `mem::replace`), [Strings](strings.md#decoding-text-to-bytes) (`std::DecodeError`, the byte decoders' error).

## Errors and absence

- **Failure is an error union, `T!E`: the value first, then the error.** `try f()` passes the error up; there are no exceptions. A reader looks for the value first, and every way a call can fail is in its signature.
- **Only an error type stands right of `!`, and one never stands left of it.** An error type declares `implements std::Error`, an interface with no functions of its own. A `std::Error` parameter borrows any error to format or log it, but `T!std::Error` doesn't compile: there is no catch-all error type, so a signature always names what can go wrong.
- **A `T!E` is only a return type or a local's type**, so an error is tested near the call that made it. It is not a parameter, a field, a variant's field, a type argument or what an optional holds: no type contains one, so `!` is always outermost, in `std`'s own source too.
- **`?` binds tighter than `!`, as every prefix does.** `?u8!ParseError` is an optional byte or an error, as `[]u8!ParseError` is a slice or an error. Since no type holds a `T!E`, a prefix can't reach past `!`, and the type reads one way with no parentheses. An optional result, `?(T!E)`, doesn't compile: it has the same three outcomes, nothing, a value or an error, and `try` couldn't reach its error before a test for null.
- **A function that may fail and returns nothing writes the error alone: `fn save(doc: Doc, io: std::Io) !std::IoError`.** A return type is a value, an error or both, `T`, `!E` or `T!E`; with neither there is none. There is no `void` for a value that isn't there.
- **Absence is `?T`; there are no null pointers or magic values.** A `??T` doesn't collapse into `?T`, because generic code needs both levels (`Ring<?u32>.get` returns one); a test for null removes one level.
- **A value is wrapped where an optional is expected, one level at a time**, and `null` takes its type from outside. So `let y: ??u8 = 5` (which level?) and `let y = null` (which type?) don't compile.

Optionals and narrowing:

- **A `?T` is unwrapped by a test for null, which narrows.** There is no unwrap syntax and no `else` after a value: `else` belongs to `if` alone. Where `x` is narrowed it has the non-null type and is read in place; nothing is moved or copied out. The usual unwrap is `if x == null { return }`, then carry on.
- **A value is narrowed at a point when every path that arrives there has it narrowed.** It is TypeScript's rule, one rule in place of a list of forms. A path is narrowed by a test (through `&&`, `||` and `!`) or by assigning a value that isn't null, a starting value included; it loses the narrowing where the value is assigned something that may be null, or borrowed with `mut` or `->` as the optional. Nothing else ends it: a call that only reads `x` can't change it, because nothing else can write to it while it is in use. A `??T` is narrowed by a test only: narrowed by `let half: ??u8 = empty`, with `empty` a `?u8`, a later `half != null` would silently test the inner level.
- **What the rule gives in loops:** the start of each pass is reached from before the loop and from the end of every pass, and the code after it from the condition failing and each `break`. A range loop may run no passes, so the state before it arrives after it too; a range over literals, as `0..<3`, is no exception.
- **Only a local, a parameter or a field path such as `s.right` can be narrowed.** A call may give something else the next time, and neither can `xs[i]` be narrowed; either is bound with `let` first.
- **Borrowing the narrowed value itself with `mut` or `->` keeps the narrowing.** `x->push(1)` borrows the `T` the optional holds, and the callee can't make the optional null through it, so a narrowed `var` is used as freely as one that was never optional. Borrowing `x` as the `?T`, or a value that holds it (`c->detach(h)` ends the narrowing of `c.tail`), ends it.
- **A narrowed value is still the optional it was declared as.** Where a `??u8` is wanted, a narrowed `?u8` is passed as the optional, not wrapped twice.
- **A narrowing made inside a `hold` or `lock` ends at its `}`**, even where carrying it out would be sound: the block is the scope of its proof. A check needed after the block belongs outside it.
- **A test for null that can't fail doesn't compile** (`never-null`, and `never-error` for `x.error`). It is dead code or a misread type; its fix removes the constant from the condition ([question 309](#open-questions)).
- **Where this differs from TypeScript.** TypeScript keeps `s.right` narrowed across `clear(s)`, which may set it to null, and the program fails at run time. Kova reads a narrowed value with no further check, so a narrowing ends wherever a write is possible, and ownership limits that to a borrow with `mut` or `->`. A `??T` keeps both levels, where TypeScript collapses `null | null`. Enum variants narrow too, through `match` ([Control flow and forms](control-flow.md)).
- **`a ?? b` gives a default:** `counts.get(word) ?? 0`. The right side runs only when the left is null, as with `&&`. Beside any other operator it is in parentheses, as `(a ?? 0) + 1`. It moves its operands when their type moves, unless the left is a view: then nothing moves, and the value is a view of either side ([Memory](memory.md#returning-a-view)). It takes an optional only, and there is no `catch`: an error says what went wrong, and a default would throw that away in two characters.
- **There is no optional chaining, `?.`.** Test the optional, then read its fields under the narrowing ([Not yet](#not-yet)).

Testing a result:

- **A `T!E` is handled as an optional is, by a test that narrows.** `r.error` is a `?E`, null when `r` holds a value. Inside `if r.error != null { }` it is the `E`; where it is known null (the `else`, or after that block leaves) `r` is the `T`, so success may come first. `match r.error` takes a `null` arm and an arm per error. `r` and `r.error` are one value: moving either moves both, and `r.error` can't be borrowed with `mut` or `->`. Moving a field out of the success blocks `own r` and `own r.error` until the field is replaced, except where a test proves that `r` holds the error. A plain error is copied, not moved.
- **A call's error is read within its statement and never kept past it**, as `if out.send(own page, io).error != null { return }`: a call has no name to narrow. Keeping `f().error` in a `let`, a field or a `return` is `error-temp`; bind the result first. An error that is plain data is copied, as any.
- **An error union can't be dropped.** A `T!E` call used as a statement takes `try` or a test. An error is thrown away on purpose with an empty block, `if log(line, io).error != null {}`, which puts `error` on the line. Any other result may be dropped, as `seen->remove(key)`.
- **An `E` given where `T!E` is expected is the error**, even where it could be wrapped into the value: in a function that returns `?E!E`, `return E.Bad` fails. A `?E` is the value: `let v: ?E = E.Bad`, then `return v`, succeeds. A narrowed `?E` is still that optional, as above, so it succeeds too; to fail with what it holds, name it as an `E` first, `let e: E = x`. A tested `r.error` is the `E`, so `return r.error` fails.
- **On a `?T!E` the error is tested first**: `!` is outermost, and `try` removes it.
- **No field of a struct or a variant is named `error`**, so `.error` on a `T!E` reads one way. `cause` is the usual name.
- **`try f()` gives the value or returns the error from the enclosing function.** It is an expression that binds to its call, so it stands in an argument, a condition or an operand: `xs->push(try parse(f))`, `try n() + 1`. On the right of `&&`, `||` or `??` it runs only if that side runs. On error the rest of the expression is skipped. As with Rust's `?`, the mark stays on the call that may leave; restricting `try` to the start of a statement made exits easier to scan for, but cost the dry run's programs 43 lines of temporaries, mostly in test assertions.
- **`try` takes a call**, not a name: a result already bound is tested.
- **Closed sets of variants are sum types, matched exhaustively**, so adding a variant makes the compiler list every place that must change. **`std`'s error types too**: a kind `std` adds is `incomplete-match` in a program that matches without `_`, which is told where it meets a new failure. Rust's `#[non_exhaustive]` makes the other choice: a `std` release breaks nothing, but each new kind goes to `_` unseen.
- **A typed hole `_`**, written where an expression is expected, asks the compiler what type is needed there and what in scope fits. In a pattern or a binding `_` discards instead ([Control flow and forms](control-flow.md)).

Error types across modules:

- **An error type is an ordinary enum or struct, and every signature names it.** There is no global error set and no inferred one. A struct suits errors whose cases share a field: `struct ParseError implements std::Error { at: usize, kind: ParseErrorKind }`.
- **`try` never converts: it compiles only where the callee's error type is the caller's**, and in a `test` block, which passes up any error. A wrap that `try` picked would go by the type a variant holds, not by what failed: with `AppError { Print { cause: IoError } }`, a failed read of stdin would be reported as `Print`, silently. That is the hole in Rust's `?` with `#[from] io::Error`.
- **Every wrap is a test written out, its variant named on its line**, as `calc` does below, and so is adding context, as `load` does. Across error types `try` is `try-wrap`, whose fix leaves the variant blank: which variant says what failed is the writer's to know, even when only one could hold the error.
- **The compiler generates formatting for every type**, error types included, so `main` can return any error and print the whole chain. The formatter appends to a `String`.
- **Development builds show an error's route, not a stack trace.** A failure starts at the expression that puts a new error into a result. Each `try` that returns it adds its own site, including a task group's implicit `try` at `}`. Each site names the file, line, column and function. A successful `try` does not record anything. Release builds neither record nor print sites.
- **The trace follows the failed result.** Testing `.error` or matching doesn't add a site. Forwarding the result without rebuilding it keeps its trace, as does returning its narrowed error directly; using that projection as the `cause` of a returned wrapper keeps the cause's sites and adds the wrapper's return site. Handling one result and later returning a new error cannot attach the handled result's sites to it. A task group carries the first failure's trace out of the worker, before the group closes; cancelled or discarded results do not supply sites. A result published without `try spawn` also keeps its own sites, but does not cancel the other tasks.
- **Only an error leaving `main` or a test prints this trace.** The existing error chain or test literal comes first, then sites from the origin outward. One trace keeps up to 16 sites nearest the origin; it says how many later sites were omitted. Trace storage is bounded per task and needs no allocation of its own. If the task has since recorded enough other failures to overwrite a saved trace, the report says that earlier sites are unavailable, rather than showing sites from another error.

```rust
enum CalcError implements std::Error {
    Parse {
        cause: ParseError,
    },
    Eval {
        cause: EvalError,
    },
}

fn calc(src: String) f64!CalcError {
    let tree = parse(src)
    if tree.error != null {
        return CalcError.Parse{ cause: tree.error }
    }
    let value = tree.eval()
    if value.error != null {
        return CalcError.Eval{ cause: value.error }
    }
    return value
}

fn load(path: String, io: std::Io) Config!ConfigError {
    let text = read_file(path, io)
    if text.error != null {
        return ConfigError.Read{ path: path.clone(), cause: text.error }
    }
    return try parse_config(text)  // text is a String here
}
```

## Panics

- **A panic is a bug, and it ends the process.** It calls the panic handler, which never returns; the default writes the kind of failure and its location to standard error and aborts. An expected failure is a `T!E`.
- **A failed check panics, and so does `panic("reason")`.** `panic` is a statement that leaves, as `return` is; its reason is a non-empty string literal, interpolation allowed, printed with the location. No build removes it. There is no `unreachable`: the word claims what `panic` does and says.
- **There is no unwinding and no way to catch a panic.** No cleanup runs and no other task continues: unwinding needs tables and a runtime library, and leaves state half-updated.
- **The program or its host can replace the handler once, at start-up**, with the allocation functions. A host can log or clean up, and an embedded target with no standard error can report its own way; a handler that returns aborts anyway. (planned)
- **Running out of memory is a panic**, because allocation isn't visible in signatures.
- **Stack overflow is a panic.** Every stack a native program creates ends in a guard page, which costs nothing while the program runs normally. [Browser tasks](compiler/wasm.md#tasks) check the stack bound in code. A library called from C doesn't own its thread and gets whatever the host does, usually a plain segfault; any other panic in a library prints and aborts the host, as in a program.
- **`stack::is_low()` says whether less than 256 KiB of the running stack is left**, so a recursion as deep as its input can return an error or go on in a task, which has 8 MiB of its own. It is asked once a level, on every stack Kova code runs on, a C host's too.
  - It is a `bool` with no size to pass: callers ask whether one more level fits, and a frame's size isn't visible in the language, differs between builds and changes with the compiler, so a number would be a guess. 256 KiB is what Clang keeps free for the same question; .NET keeps 128 KiB.
  - It is true where the stack's end isn't known, as on a stack a C program switched to itself, so false always means room.
  - It takes no capability, though the answer depends on the machine and build: an overflow already does, and asking for one would shut out the pure parsers it is for.
  - An unlimited main stack counts as 1 GiB. On Linux a limit raised after the program started doesn't count, as other mappings may lie in the room it promises; a library, which can't know the limit its host started with, counts on at most 8 MiB of the first thread. A limit that C code lowers later isn't seen. Under `--sanitize=thread`, where 32Ki nested calls are the limit, it is also true once fewer than 8Ki are left.
- **Development builds add the values involved and a stack trace; release builds report the kind and the location.** An Android or iOS library reports values and the location in both modes and never tries to trace the app's stack. A function's panic names its own line, and `std`'s names the line of the call from outside `std` ([Builds](compiler/build.md#implementation)); the trace names every caller, so a test helper's misuse is found from it. Each frame names the line of the call it is in; a frame that is dropping a value names where the drop happens, the `}` of the scope that ends or the line that reassigns or leaves, whichever calls before it ran. A development image carries a table of its functions' calls that the trace is read from; code pays nothing per call for it.
- **The test runner runs tests in a child process**, so a panic fails one test and the run continues, and a test can expect one: `test "…" panics "…"` ([Tests](tooling.md#tests)).

## Costs accepted

- **One bug ends every in-flight request in the process.** A server can't contain a panic to one task; the answer is to restart the process or run risky work in a separate one.
- **A library that panics takes its C host down with it**, as a crashing C library does.
- **Running out of memory can't be handled gracefully**, which matters most on embedded targets.
- **A narrowed name has a type its declaration doesn't show.** Forty lines below `if n == null { return }`, `n` is a `u32`, though `counts.get` returned a `?u32`. The compiler checks every use; the reader of a diff takes it on trust.
- **Optional field access takes a null test, not `?.`.** A field with a default can need a six-line once-assigned `let`, but the ordinary narrowing, optional types and ownership rules stay as they are.
- **A deeply nested untrusted input can still end the process** through stack overflow, though with a clear message. Parsers facing untrusted input count depth themselves, which gives a limit they can document. `stack::is_low()` guards what a count can't: a small or part-used stack, and a recursion that goes on in a task. Embedded targets with no memory protection get no detection.
- **`_` has two jobs:** it discards in a pattern or a binding, and it is the typed hole in an expression. A local named with `_` first is a third thing, a value kept unread for its drop ([Memory](memory.md)).
- **Every wrap is four lines where `try` would be one**: the `let`, the test, the `return` of the variant and the `}`. In the dry run's programs, wraps are 112 of 3,879 lines, a quarter of the code that handles errors; the error types and their `format` functions are the rest. Every shorter form costs more than it saves (see [Alternatives considered](#alternatives-considered)).
- **`.error` reads two ways, by where it stands.** In `if got.error != null {` it is a `?E`, and inside the block, in `return got.error`, it is the `E`. It looks like a field, so no field may be named `error`. A test whose error is used can't stand on a call, so the result takes a name, as `let stored = cache->put(key, val)`. `got.error != E.TimedOut` is true when there is no error.
- **A result that isn't an error union can be dropped with no mark**, such as the value `remove` hands back.
- **A wrapper error enum at each module boundary**, and a nested `match` to reach a deep cause.
- **A Zig writer may read `!std::IoError` as Zig's `!T`**, any error with a value of type `T`. Only an error type stands right of `!`, so Zig's `!u8` doesn't compile.

## Alternatives considered

| Idea | Why not |
|---|---|
| Error first, `E!T`, as in Zig | A reader looks for the value first, and most languages put it first |
| Postfix optional, `u8?` | `u8?!ParseError` puts two marks together. Every other one-type modifier is a prefix (`[]u8`, `[4]u8`, `mut`, `own`), so `[]u8?` would need a rule for which it wraps; `?[]?u8` reads left to right |
| An optional result, `?(T!E)`, beside `?T!E` | Both hold nothing, a value or an error: two spellings of one type, the second tested for null before `try` can reach its error. A type whose three outcomes have names is an enum. `std` never wrote one; allowing it later with parentheses breaks no program |
| Parentheses where `?` meets `!`, `(?T)!E` | They kept `?T!E` from reading as `?(T!E)`, which no longer exists, and every fallible `next` and `read` in `std` carried them |
| `void!E`, as Zig's `!void` and Rust's `Result<(), E>` | `void` stood only here: a function that returns nothing already writes no type |
| `throws E` after the return type, as in Swift and Java | Reads as an exception, and there are none; a local's type would read `let r: String throws LoadError` |
| `Result<T, E>` and `Option<T>` as generic enums, as in Rust | Heavier on every signature (half of the dry run's would be `Result<void, E>`); it reads as an ordinary enum and invites a `match` beside the test that narrows |
| No error type in the signature, as Zig's `!T` | It would mean one of three things. Inferred from the body: a body is checked from signatures alone. Any error: the dynamic interface below. The module's own type: not on the line, and passing up another module's error needs the long form anyway |
| A global set of error names, as in Zig | No payloads, and the convenient form needs inference across functions |
| Closed unions of error types that `try` widens into, `T!(ParseError \| IoError)`, as Zig's error sets, Hare's tagged unions, Roc's tags | Membership isn't provenance: two reads of one error type that mean different things (an optional config, required credentials) can't be told apart, which a variant does. A member added changes every exhaustive `match` and every signature that passes it up |
| `stack::remaining() ?usize`, Rust's `stacker::remaining_stack`; `stack::has_room(n)` | Nothing exact to compare the number with, and every call would guess one. A program that needs more than 256 KiB between two asks would bring `has_room` |
| Anonymous error unions, `T!A\|B` | Signatures grow up the stack: a new deep error changes every signature above |
| One dynamic error interface, as Go's `error` | Needs owned interface values, and isn't exhaustive |
| A message-only error type, as Go's `fmt.Errorf` or Rust's `anyhow` | Tests assert typed errors (the dry run's programs: 76 checks of an error's variant, never of a message), and a signature lists every way a call fails. Two styles, as Rust's split between `thiserror` and `anyhow`, and a catch-all by another name |
| A message on each variant that becomes the type's `format`, as Rust's `thiserror` `#[error("…")]` | Sugar over an exhaustive `match`, which already fails to compile when a variant is added; it saves about 4% of lines and removes no mistake. One variant that needs logic sends the whole enum back to a function |
| User conversions that `try` calls, as Rust's `From` | `try` would run code defined elsewhere, and pick the wrap by type rather than by what failed |
| Naming the variant at the `try`, as `try f() into E.Read` | Sugar that removes no mistake: the wrap written out names its variant on its line already. It covers only a variant of one field, half of the dry run's wraps, and on one line passes 100 columns |
| Go's two results, `let text, err = f()` | The function returns one value and the call would show two. Go can write it because both always exist, which is also why Go can't stop the wrong one being used |
| Unwrapping with `else`, as Zig's `orelse` and Rust's `let … else` | A reader took `let n = f() else { return 0 }` to give `n` the 0. The guard, `if x == null { return }`, is two lines more, can't be misread, and is as safe, because the compiler checks the narrowing |
| `else` or `orelse` as the default operator, `counts.get(word) else 0` | `else` would have two jobs and suggests a block may follow. `??` is known from TypeScript, C# and Swift |
| A default as a function, `counts.get(word).or(0)`, as Rust's `unwrap_or` | An argument is always evaluated, so a fallback that is a call would run when it isn't needed. An operator skips its right side, as `&&` does |
| A mark on every dropped result, as Zig's `_ = f()` | Noise on calls such as `remove`, whose result is often unwanted. An error union still can't be dropped, and `if f().error != null {}` drops one with `error` on the line |
| A `T!E` as a parameter or a field, to store a result | The error would be tested far from the call that made it. To revisit if programs keep collecting errors by hand; loosening breaks no program |
| `unreachable` | The word claims something; `panic` says what happens and gives the reason |
| A `panic` that release builds remove | A statement named `panic` that sometimes doesn't, and undefined behaviour when the writer was wrong. C's `abort()`, Zig's `@panic` and Rust's `panic!` stay in every build too. The cost is one predicted branch |
| Unwinding and catching a panic, as with Rust's panics | Needs unwinding tables and a runtime library, and leaves state half-updated |
| A mark that makes a function's panics name its caller's line, as Rust's `#[track_caller]` | The writer must know to add it, and one added where the bug is the function's own names a confident wrong line. The development build's trace gives the caller anyway |

### Not yet

- **Optional chaining, `s.right?.size`.** Possible, but it needs decisions about how far a null propagates, optional fields, generic `??T`, and moves or views of owned fields; a conditional call adds skipped arguments and effects. Go, Rust, Python, Zig and C have none.
- **A panic that ends only the current task.** Needs unwinding, or leaks what the task owned. Nothing can depend on a panic being fatal, so it can be added.
- **A stack trace in release builds.** The development build's table of call sites, read only at a panic, would add about 8% of the code's bytes to each image.
- **A stack-depth check at the start of every function, as in Go.** A few instructions on every call; an option for embedded targets with no memory protection.

## Open questions

- **Detached error values.** A direct wrap through `cause: result.error` carries sites. If code instead detaches the error into an ordinary value, passes it to a helper, or saves it in a separate wrapper value before returning it, recording starts again when it next becomes a failure. This keeps ordinary values and their operations unchanged. Revisit if real wraps lose useful sites this way; carrying provenance through arbitrary ordinary values would require changing their representation or tracking their copies.

- **305: A file's error that names its file.** `std::IoError` holds no path, so every program that reads a file wraps the error to add it (half of the dry run's wraps), and one that forgets prints "no file or directory has the path" without the file. Rust has this flaw (the `fs-err` crate exists to fix it); Go's `os.PathError` doesn't. Lean: Go's model, `fs` calls fail with the operation, the path and the kind, and an open file keeps its path, so a read's error names it too. To settle: a copy of the path per open; the error allocating on failure; `e == std::IoError.NotFound` becoming a test of its kind; streams and sockets keep `IoError`.

### Question 309: a test that can't fail, and where its constant goes

The fix of `never-null`, and of `never-error`, replaces the test. Does its constant stay where the test was, or go through what is around it?
```kova
if a != null && n > 1 {                       // a narrowed. A: if n > 1 {   B: if true && n > 1 {
if r.error != null { total = 1 } else { return r }    // A: return r   B: "remove the test", in words
```
- **A: folded** (recommended) — through `&&`, `||` and `!` as far as the constant decides them; a whole condition removes the `if`, the `else if` or the loop, or writes the block that runs in its place
  + the code reads as if it had been written right; the branch that can't run goes
  − a bigger edit: a name only the removed code used is left unused, and its own error follows
- **B: the constant in place** — `true` or `false` where the test was; a whole condition, "remove the test"
  + the smallest edit  − leaves `true && n > 1`, `!(false)`, `if true {`, which a reviewer reads as a mistake; "remove the test" of `for r.error != null {` reads as "make the loop endless"
Why A: a constant left in a condition is code nobody writes; Rust's Clippy (`nonminimal_bool`, `overly_complex_bool_expr`) suggests the simplified expression too; Go's `nilness` analyzer reports "tautological condition" with no fix.
Confidence: high; a writer who keeps dead branches on purpose, as a guard for later, would change it.
Easiest to reverse: either (a fix's text, no language change).
