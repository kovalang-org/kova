---
id: overview
title: Kova Overview
section: start
summary: What Kova is, one annotated program, key differences from Rust, Go and Zig, kova doc, the topic index and std map
aliases: [start, intro, cheatsheet, quickstart, kova, help, index, rosetta]
---

# Kova Overview

- [Getting Started](#getting-started): Run `kova init hello`, then `kova run` and `kova test` inside `hello`.
- [Rosetta Stone](#rosetta-stone): Read one program showing views, moves, optionals, errors and `io`.
- [Key Differences](#key-differences): `let` binds once, `var` changes; `->` changes a receiver and `own` moves a value.
- [Using kova doc](#using-kova-doc): Use `kova doc <topic>#<section>` or search with `kova doc --search`.
- [Topics](#topics): Find the language guide or recipe by topic name.
- [Standard Library](#standard-library): Find a module by what it does; list its API with `kova doc <module>`.

A native language with value semantics: one owner per value, no GC, no exceptions, no hidden I/O, and a native C ABI. Syntax is close to C, Rust, Go and Zig; most compiler errors carry the fix.

## Getting Started

```sh
kova init hello
cd hello
kova run
kova test
```

The program prints `Hello, Kova!`. Edit `src/main.kova` to change it. To turn an existing directory of loose sources into a package instead, see `kova doc cli#init`.

## Rosetta Stone

```kova
import std
import std::stdout

pub struct Task {
    pub title: String,  // String, List, Map, Set need no import
    pub done: bool = false,  // a default: `..` in a literal fills it
}

pub enum TitleError implements std::Error {
    Empty,
}

pub fn Task.parse(line: String) Task!TitleError {
    let title: String = line.trim()  // a view into `line`, not a copy
    if title.len() == 0 {
        return TitleError.Empty
    }
    return Task{ title: title.clone(), .. }  // `.clone()` copies out of the view
}

fn main(io: std::Io) !std::IoError {
    var tasks = List<Task>.new()
    for line in ["  write docs ", "", "ship it"] {
        let task: Task!TitleError = Task.parse(line)
        match task.error {
            null => tasks->push(own task)  // `->` changes `tasks`; `own` gives `task` up
            TitleError.Empty => try stdout::print("skipped an empty line\n", io)
        }
    }
    let last: ?Task = tasks.get_last()  // a view into `tasks`, or null
    if last != null {
        try stdout::print("last: ${last.title}\n", io)  // `last` narrowed to Task
    }
}
```

## Key Differences

- **Calls show effects.** `x.f()` reads `x`; `x->f()` may change it; `f(mut x)` borrows `x` writable; `own x` moves.
- **Copy or move.** Plain data copies. Moving a named owner into storage or an `own` parameter takes `own x`; `return x` needs no `own`. To keep the original, use `.clone()` if the type allows it. See `kova doc ownership#plain-data`.
- **Views, not references.** `let n: String = user.name` views a place read-only (plain data is copied); `mut xs[i]` views it writably. A struct literal holding views is itself a view, not a value you can store in a `var`; a function returns one only of a parameter it names: `fn tail(xs: []u8) []u8 in xs`.
- **Errors are values.** `T!E` is a value or an error; `?T` is a value or `null`. No exceptions, `?` operator or unwrap: `try f()` (a call, never a bound name) passes the error up, or test `r.error` / `x != null` to narrow.
- **No hidden state.** I/O, clocks and OS randomness need an `io: std::Io`. There are no mutable globals.
- **Arithmetic uses symbols.** Calls by name do not overload. For plain data, declare `fn (a: Point) + (b: Point) Point` in the operand type’s module. The operand types select the declaration; `a += b` uses it when the result has `a`’s type.
- **Methods.** A free function whose first parameter is a struct or enum of the same module must be declared on that value: `fn (r: Rect).area() u32`, not `fn area(r: Rect) u32` (`attach`). See `kova doc modules#modules` for exceptions.
- **Loops.** `for` is the only loop: `for x in xs`, `for i in 0..<n`, `for i, x in xs`, a condition alone `for n > 0 { }`, and `for let x = q->pop() { }` until `null`. `while` and `0..n` are errors naming the fix.
- **Text.** A `String` is bytes, UTF-8 by convention, with no `+`: join with interpolation, `"${a}: ${b}"`. To build text incrementally, append to a writable `String`. `'x'` is a `u8`; a byte is `s[i]`. See `kova doc strings`.

  ```kova
  pub fn greet(name: String) String {
      var out = ""
      out->append("Hello, ${name}!\n")
      return out
  }
  ```

- **One way per job.** `if` and `match` have no value. `let mut`, `x++`, `a ? b : c`, `;` are errors naming the fix.
- **Development checks can edit your files.** `kova check`, `run`, `test` and `build` format sources, fill in required `->`, `mut` and `own` marks where the choice is clear, and write missing local types after a clean check. `kova check` can report errors in unreached function bodies as warnings. `kova check --release` reports formatting, missing marks and missing required types as errors instead of rewriting sources automatically, and treats warnings as errors.

## Using kova doc

```text
kova doc <topic>[#<section>]      a guide, e.g. kova doc ownership#views
kova doc <module|Type|Type.fn>    API of std, this package or a cached dependency (kova doc List.push)
kova doc -s <words...>            ranked search over topics and APIs (--search)
kova doc --src <symbol>           a symbol's source
kova doc --list [std]             one line per public symbol (--json instead: JSON)
```

To choose between names, prefix a topic with `topic:`, a standard module with `std::` or a package module with `pkg:`.

Quote a name with `->`, `<`, `>` or `[]` for the shell: `kova doc 'fs::RandomAccessFile->write_at'`, `kova doc '[]T.sort'`. Unquoted, the shell reads `>` as a redirect: it writes the output to a file named after the rest of the word and shows nothing.

## Topics

- `syntax`: layout and newlines, naming, `let`/`var`/`const`, literals, operators and parentheses, formatting
- `types`: integers and floats, scalar math, conversions, structs, enums, type aliases, arrays and slices
- `simd-vectors`: lanes, masks, loads and stores, reductions
- `ownership`: plain data and moves, parameter modes, views, recursive data, handle maps, cleanup
- `errors`: `T!E`, `try`, checking results, optionals, panics
- `control-flow`: blocks, `if`, `match`, loops, iterators, `break` and `continue`
- `strings`: `String` and bytes, multiline strings, interpolation, formatting, searching, ASCII and UTF-8
- `generics`: interfaces, generic functions and types, constraints, function values
- `modules`: modules, imports, `pub`, packages, dependencies, file names
- `io`: capabilities, `main`, deadlines, stdout and stderr, time, `IoError`
- `concurrency`: task groups, `spawn`, channels, mutexes, cancellation, thread safety
- `tests`: test files, simulated worlds, seeds, assertions, panic tests, `debug_print`
- `c-abi`: calling C, C types and handles, raw pointers, exports, linking
- `javascript`: functions a web page calls, what crosses, waiting
- `cli`: commands, dev and release builds, flags, outputs
- `platforms`: building for another platform with `--target`
- `collections`: sorting, binary search, filtering, `List`, `Map`, `Set`, handle maps, heaps
- `files-and-os`: files, lines, compressed data, directories, paths, flags, environment, processes, terminals
- `json-and-serde`: structs and enums to and from JSON, optional fields, dynamic JSON, wire tests
- `csv-files`: read, filter and write CSV rows and structs
- `logging`: levels, JSON and text on standard error, shared fields and slow readers
- `regular-expressions`: making a pattern once, whole or part matches, groups by name, replacing, a tokenizer
- `http-tls`: HTTP routes, JSON bodies, streaming, serving, testing handlers, the client
- `network`: TCP, certificates, cryptography and passwords

## Standard Library

`String`, `List<T>`, `Map<K, V>`, `Set<T>` and the numbers need no import; the rest is in `std` and `std::<name>`.

- **Core**: `std` (`Io`, `Duration`, `Instant`, `Timestamp`, `IoError`, `HandleMap`, `Channel`, `Mutex`, heaps, readers, writers, interfaces `Equality` `Order` `Hash` `Format` `Error` `Cleanup`), `mem`, `math`, `simd`, `stack` (is the call stack low?)
- **Text and encoding**: `ascii` `utf8` `unicode` `regex` `hex` `base32` `base64` `base64url` `checksum` (CRCs) `gzip` `zlib` `raw_deflate` `zstd` `serde` `json` `csv`
- **I/O and OS**: `stream` `stdout` `stderr` `log` `time` `fs` `path` `env` `flags` `process` `tty`
- **Network and security**: `net` (TCP) `http` `httptest` `tls` (client) `x509` `crypto` `random`
- **A web page**: `browser` (elements, the address, kept text; only for `browser-wasm`)
- **C and testing**: `ptr` (raw pointers, C strings), `testing`
