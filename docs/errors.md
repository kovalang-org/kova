---
id: errors
title: Errors, Optionals and Panics
section: language
summary: Error unions T!E, try, checking r.error, optionals ?T with null narrowing and ??, and panic
aliases: [error, errors, result, try, catch, throw, exception, error-handling, optional, option, null, nil, nullable, maybe, unwrap, narrowing, default, panic, abort, crash, stack overflow, recursion, stack size]
section_aliases:
  propagation: ["errors#try"]
  checking-results: ["catch"]
  optionals: ["unwrap"]
  panics: ["panic"]
---

# Errors, Optionals and Panics

- [Error Unions](#error-unions): `T!E` holds a value or a specific error type.
- [Propagation](#propagation): `try f()` passes the error up unchanged.
- [Checking Results](#checking-results): Test `.error` to handle it where it occurs.
- [Error Traces](#error-traces): Development traces show where an escaping error travelled.
- [Optionals](#optionals): Test `?T` against `null` before using the value.
- [Panics](#panics): `panic` aborts; it is not a recoverable error.
- [Stack Size](#stack-size): Use `stack::is_low()` to bound recursion.

An expected failure is a value, `T!E`. Absence is `?T`. A bug is a `panic`. No exceptions, no unwinding, no catch-all error type, no `?.` and no `.unwrap()`: a test narrows the value instead.

## Error Unions

- `T!E`: value first, error second. A function that may fail and returns nothing writes the error type alone: `fn save(doc: Doc, io: std::Io) !std::IoError`. There is no `void` (`void-type`); Zig's `!u8`, with no error type right of `!`, is `error-order`.
- An error type is an enum or struct that declares `implements std::Error` (needs `import std`). No catch-all: `T!std::Error` is `error-type`. A parameter `e: std::Error` borrows any error, to format or log it.
- `T!E` is only a return type or a local's type; as a field or parameter it is `result-place`.
- `?` binds tighter than `!`, as `[]` does: `?u8!E` is an optional byte or an error, `[]u8!E` a slice or an error. On a `?T!E`, `try` removes the error and leaves the `?T`. An optional of a result, `?(T!E)`, is `result-place`, and the formatter drops the pair in `(?T)!E`.
- Return a `T` or an `E` directly (`null` too for `?T!E`); it is wrapped.
- A `T!E` call used as a statement without `try` or a test is `dropped-error`. To discard an error on purpose, leave the test empty: `if log(line, io).error != null {}`.
- Matching a standard-library error enum is exhaustive too: cover every variant or use `_` for the cases you handle together.
- No struct or variant field may be named `error` (`reserved-name`): `cause` is the usual name.

## Propagation

- `try f()` gives the value, or returns the error from the enclosing function. It binds to the call: `try count() + 1`, `xs->push(try parse(s))`.
- `try` takes a call (`try-operand`). Outside a test it needs a function returning `T!E` (`try-outside`) with the same error type (`try-wrap`). A test can fail with any error type. A `try` of a `!E` call stands on its own line (`try-void`).
- `try` never converts. To wrap, test `r.error` and return the variant that says what failed.
- Rust's `f()?` is `question-try`: write `try f()`, or `(try f()).x` before a field. On an optional, `x?` is `unwrap`: test it for null.
- One form per job, enforced:
  - `return f()` with the same error type is `return-try`: write `return try f()`.
  - Returning a result local, or a call with another error type, is `return-result`.
  - `if r.error != null { return r.error }` straight after binding `r` is `use-try`: write `let r: T = try f()`.

```kova
import std

pub enum ParseError implements std::Error {
    NotNumber,
}

pub fn parse_u16(s: String) u16!ParseError {
    let n: ?u16 = u16.parse(s.trim())
    if n == null {
        return ParseError.NotNumber
    }
    return n
}

pub fn parse_all(items: []String) List<u16>!ParseError {
    var out = List<u16>.new()
    for s in items {
        out->push(try parse_u16(s))
    }
    return out
}
```

## Checking Results

`r.error` is a `?E`, null on success. Testing it narrows both sides:

- Inside `if r.error != null { ... }`, `r.error` is the `E`. If that block leaves (`return`, `break`, `continue`, `panic`), `r` is the `T` after it. Its `else`, or `if r.error == null`, makes `r` the `T`.
- `match r.error` takes a `null =>` arm, where `r` is the `T`, and an arm per error. There is no `Ok(v)` or `Err(e)` pattern (`ok-err`).
- Moving an owned error out of a temporary `f().error` is `error-temp`: bind the result first.
- On `?T!E`, test the error before testing for null (`error-first`).
- Using `r` as a `T` without a test is `result-value`; where a test doesn't hold, as inside the error branch, on some paths only or after a change, `maybe-error`. A test that can't fail is `never-error`.

```kova
import std

pub enum LoadError implements std::Error {
    Missing,
    Denied,
}

pub fn load(name: String) String!LoadError {
    if name != "app" {
        return LoadError.Missing
    }
    return "port=80"
}

pub fn load_or_empty(name: String) String!LoadError {
    let r: String!LoadError = load(name)
    match r.error {
        null => return r
        LoadError.Missing => return ""
        LoadError.Denied => return r.error
    }
}
```

To report a failure and return absence, test the result, log the error, and return `null` in that branch. On the other branch the result is the value. Use this when callers don't need to distinguish kinds of failure.

```kova
import std
import std::fs
import std::stderr
import std::testing

fn read_config(path: String, io: std::Io) ?String {
    var file: fs::FileReader!std::IoError = fs::FileReader.open(path, io)
    if file.error != null {
        stderr::print("${path}: ${file.error}\n", io)
        return null
    }
    let text: String!std::IoError = file->read_all(4096, io)
    if text.error != null {
        stderr::print("${path}: ${text.error}\n", io)
        return null
    }
    return text
}

test "report a missing config and return null" (sim: testing::World) {
    testing::expect(read_config("config.txt", sim.io()) == null)
    testing::expect(sim.stderr() == "config.txt: no such file or directory\n")
}
```

## Error Traces

When an error leaves `main` or fails a test in development mode, look below the error for `error trace:`. It lists recorded sites, such as where the error was returned and the `try` calls it passed through. Release builds still report the error but don't print this trace. A panic is different: it aborts rather than returning an error.

## Optionals

- `?T` holds a `T` or `null`. `??T` doesn't collapse. `null` takes its type from context (`untyped-null`: write `var x: ?u32 = null`).
- **Narrowing:** `x` is the `T` wherever every path there proved it non-null: inside `if x != null`, after `if x == null { return }`, right of `x != null &&` and `x == null ||`, in `for x != null { }`, and after assigning it a non-null value (a non-null starting value counts).
- Only locals, parameters and field paths (`s.right`, `a.b.c`) narrow. A call or index is `not-a-path`: bind it with `let` first.
- Narrowing ends where the value is assigned something that may be null, or where it or a value holding it is borrowed with `mut` or `->` as the optional. Borrowing the narrowed `T` (`x->push(1)`) keeps it.
- Using `x` as a `T` without a test is `optional-value`; where a test doesn't hold, as in the null branch, on some paths only, after a change or on a later pass of a loop, `maybe-null`. A test that can't fail is `never-null`.
- **`a ?? b`** gives `b` when `a` is null; `b` runs only then. `b` has the item type (`optional-default`: nest `a ?? (b ?? 0)`). On owners both sides move: `own x ?? own d`. On a `T!E` it is `result-default` (there is no `catch`).

```kova
import std::testing

pub struct Shelf {
    pub label: ?String,
    pub count: ?u32,
}

pub fn (s: Shelf).describe() String {
    if s.label == null {
        return "unlabelled"
    }
    return "${s.label}: ${s.count ?? 0}"
}

test "describe" {
    testing::expect(Shelf{ label: "tools", count: null }.describe() == "tools: 0")
}
```

```kova error[not-a-path]
pub fn first_or_zero(xs: []?u32) u32 {
    if xs.len() > 0 && xs[0] != null {
        return xs[0]
    }
    return 0
}
```

A narrowing learned inside `hold` or `lock` ends at the closing brace. Test outside the block if you need the narrowing afterwards.

## Panics

`panic("reason")` is a statement, on its own line or as a `match` arm's statement. The reason is one non-empty string literal, interpolation allowed (`panic-reason`).

- Integer overflow, integer division by zero and out-of-range indices and slices panic unless [runtime checks](cli.md#release-settings) are off. Out of memory and a stale handle passed to `at` or `remove` on a `std::HandleMap` still panic.
- A panic prints the reason and source location to stderr and aborts. It can't be caught, runs no cleanup, and isn't compiled out by `--release`.
- A development build also prints a stack trace.
- A test expects one with `test "name" panics "message prefix" { ... }`: `kova doc tests#panic-tests`.

## Stack Size

A stack overflow panics in a Kova program. In a library called from C, the host handles it.

- Native `main` and tests use the process stack. On Linux, see `ulimit -s` for its limit.
- A native task gets 8 MiB. In a `taskgroup (cpu)` up to 1 MiB of that may hold the calls that wait for it.
- Don’t rely on a recursion depth measured in one build: frame sizes can change.
- Recursion as deep as its input needs a depth limit, or a loop over a `List` used as an explicit stack. For a limit you document, count levels.
- `stack::is_low()` (`import std::stack`) is true when less than 256 KiB remains or the stack limit is unknown. On `browser-wasm` a task gets 256 KiB and the threshold is 128 KiB. Ask once a level, before the level's work. When it is true, a parser returns an error:

```kova
import std
import std::stack
import std::testing

pub enum ParseError implements std::Error {
    TooDeep,
    Unclosed,
}

// How many bytes the bracket at `at` and all inside it take: 4 for "[[]]".
pub fn brackets(text: []u8, at: usize) usize!ParseError {
    if stack::is_low() {
        return ParseError.TooDeep
    }
    var end: usize = at + 1
    for end < text.len() && text[end] == '[' {
        end += try brackets(text, end)
    }
    if end == text.len() {
        return ParseError.Unclosed
    }
    return end + 1 - at
}

test "a million open brackets are an error, not a panic" {
    let open = [1_000_000]u8.filled('[')
    testing::expect(brackets(open, 0).error != null)
}
```

Work that must finish goes on in a task, which has a stack of its own:

```kova
import std
import std::stack

struct Tree {
    children: List<Tree>,
}

pub fn (t: Tree).count(cpu: std::Cpu) usize {
    if stack::is_low() {
        let below: usize
        taskgroup (cpu) {
            below = spawn t.count(cpu)
        }
        return below
    }
    var total: usize = 1
    for child in t.children {
        total += child.count(cpu)
    }
    return total
}
```
