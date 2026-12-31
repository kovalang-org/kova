# Names, modules and packages

Part of the [design brief](README.md). Related: [Memory](memory.md) (`mut` and `->` at a call), [C ABI](c-abi.md) (C libraries in packages).

## Names, calls and modules

- **A module is a directory.** Its files share one namespace and can reference each other freely. Cycles are allowed inside a module and forbidden between modules, directly or through others; the error names the circle. A directory lets recursive code span files without forcing it into one.
- **Imports name modules only.** `import std::http` binds `http`, and a name is reached through the module's last name: `http::Client`, never `std::http::Client`. There are no wildcards, relative paths, re-exports, default exports or imports of single items, so a symbol has exactly one import path and one spelling at a use. An alias is allowed only when two imported modules share a last name: `import shop::old::util as old_util`. Another module's function, constant or type written bare, as `one()` or `Price`, doesn't compile: a bare capitalised name is always this module's or a built-in container.
- **A type alias names an existing type; it doesn't define a new one:** `type Scores = List<u32>`. A name for a repeated type can say its role without adding conversions or a wrapper type. An alias names one concrete type, a generic instance included, takes no type parameters and has no functions of its own. A `pub` alias needs its target public. An error that compares types names the alias where the code wrote one, then what it stands for.
- **`::` follows a module; `.` follows a type or a value.** `http.get()` and `resp.get()` would otherwise look the same, and `::` after types too is dense.
- **Capitalisation is enforced:** types, type parameters and enum variants are capitalised, constants are `SCREAMING_SNAKE_CASE`, and other names are lowercase. A type or variant name has no two capitals in a row and no `_`: `HttpClient`, not `HTTPClient` or `Http_Client`, so a name has one spelling. A name after `c::` is spelled as C spells it.
- **After a lowercase name, `<` is less-than unless spelling makes it type arguments.** It starts type arguments only when every name inside is a type's (type-shaped, a built-in type, a module before `::`, or a constant as an array's length) and no operand follows the closing `>`. Casing makes this decidable without knowing what a name refers to: no value is spelled as a type, and comparisons don't chain. So `zero<u32>()` and `let read = json::deserialize<Order>` have type arguments, and `both(lo < n, n > (hi ?? 0))` is two comparisons. A `c::` name never takes type arguments. Rust needs `::<>` and Go `f[int](x)` for this; C# decides by the token after the `>` as Kova does (see the open question below).
- **Every constant uses `SCREAMING_SNAKE_CASE`: a declared `const` and a constant on a number type, `u64.MAX`, `f64.INF`.** `MAX_CONNS` tells a reader at the use that the value is fixed at compile time, unlike a local, and one rule holds wherever the value lives, as Rust spells it; a constant never shares a name with a function (`f64.MAX` beside `math::max`). A constant name has two adjacent capitals or an underscore, so `MAX` is distinct from type-shaped names such as `T` and `V2`, which keeps `<` decidable: `MAX_CONNS < n` is a comparison. An `export c const` keeps its name in C.
- **File and directory names are lowercase `snake_case`**, with suffixes after dots: `lru.kova`, `lru.test.kova`, `backend.linux.kova`. How a module is split into files is not enforced; by convention a file is named after its main type or topic.
- **Four containers are the language's own: `String`, `List<T>`, `Map<K, V>` and `Set<T>`.** They are written bare, in every file, with no import. They are the string, list, map and set mainstream languages ship under these names, so a writer knows the list without looking it up. The list is closed: a container added to `std` is written with its module. They are capitalised because they own what they hold and move; a lowercase built-in name, as `u32`, is plain data and is copied ([Memory](memory.md)).
- **No module declares a type named `String`, `List`, `Map`, `Set`, `Ptr` or `AnyPtr`, nor a type parameter.** So a bare `Map` is the built-in map on every line of every file. Shadowing it, as Java, TypeScript, Python and Rust allow, would make `Map` mean a module's own type there and give the built-in a second spelling; Zig forbids shadowing its primitives too.
- **Every other type of `std` is qualified:** `std::Io`, `std::Duration`, `std::Mutex`, `std::IoError`, and the interfaces `std::Error`, `std::Equality`, `std::Order`, `std::Hash`, `std::Format`, `std::Reader`, `std::Writer`. Naming one needs `import std`. The interfaces' names are the ones a module wants for its own type, as `json::Error`.
- **`std` is a package, and its root module holds only types:** those other modules' signatures name, and the capability types a program creates. It has no free functions: the qualifier on a call names its domain, as a package's name does (`json::parse`), and `std` names none. Each domain is a module of its own, such as `std::fs`, `std::time` and `std::http`. A user package's root module may hold functions. No module can be named `io` or `cpu`, the names of capability values ([Effects](effects.md#effects)).
- **A name in `std` is Kova's word, spelled out, unless its short form is canonical.** Four rules, in order:
  1. **Kova's word first.** A concept Kova already names keeps that name wherever it appears, and a family's names agree: `open` gets every resource, `std::Mutex` beside `std::ReadWriteMutex`. Other languages' names are evidence, never votes, and the compiler's fix maps them to Kova's (`recv` → `receive`).
  2. **Every word is spelled out, unless the short form is canonical:** the shortened or joined form at least half of C (with POSIX), Go, Rust, Zig, Python and JavaScript (with Node) give that concept. A canonical form is used where there is one: `fs`, `len`, `cwd`, `basename`.
  3. **A term of art is its own canonical form:** the name a protocol, a standard or an algorithm has, as `tls`, `x509`, `Aead`, `sha256`.
  4. **A canonical name keeps the meaning it has there.** Kova may make it total, answering where the original fails only on a state its goal already covers (`mkdir` on a directory that exists), or promise more (`readdir` sorted); never a different answer to the same input (Python's `basename("a/b/")` is `""`, POSIX's `b`). One Kova name never means two things.

  | Name | Rule | Why |
  |---|---|---|
  | `len` | canonical | Go, Rust, Zig, Python `len`; C `strlen` |
  | `fs::cwd` | canonical | C `getcwd`, Zig `getCwd`, Python `os.getcwd`, Node `process.cwd`; Go `Getwd`, Rust `current_dir` |
  | `path::basename`, `path::dirname` | canonical, POSIX's meaning | C, Zig, Python, Node; Go `Base`/`Dir`, Rust `file_name`/`parent` |
  | `path::extension` | spelled out | Go `Ext`, Node `extname`, Python `splitext`; Rust, Zig `extension`: no short form has three |
  | `receive` | spelled out | only Rust's channel says `recv`; C's, Python's and Zig's `recv` is a socket's, another concept |
  | `std::Equality`, `std::Order` | spelled out | only Rust says `Eq`, `Ord` |
  | `ascii::equal_ignore_case`, `unicode::equal_ignore_case` | spelled out | only Rust says `eq` (`assert_eq!`, `eq_ignore_ascii_case`); Zig `expectEqual`, Python `assertEqual`, Node `assert.equal`, Go `EqualFold` |
  | `unicode::case_fold` | term of art | Unicode's "case folding" (`toCasefold`, CaseFolding.txt); a bare `fold` would read as a reduce |
  | `std::ReadWriteMutex` | Kova's word | `Mutex` is Kova's; `RwMutex` is Go's alone, and `RwLock` another word |
  | `net::Connection.open`, `List.push` | Kova's word | `open` gets every resource; `connect` and `append` get the fix |
  | `fs::readdir`, `mkdir`, `readlink` | canonical, joined | C, Node `readdir`; C, Go, Python, Node `mkdir`, `readlink`. `mkdir` makes parents and takes a directory that exists: total, rule 4 |
  | `crypto::AeadAlgorithm` | term of art | RFC 5116's AEAD |
  | `Ptr<T>`, `std::ptr` | canonical | C `intptr_t`, `ptrdiff_t`; Rust `std::ptr`; Zig `@ptrCast`, `@intFromPtr`. Go `unsafe.Pointer` and Python `ctypes.POINTER` spell it out |

  Why the count gates only short forms: a short form reads only to a reader who already knows it, so it must be established, and the count is a test two people apply alike, where "well known" has no edge. Why Kova's word comes first: another language's word costs an agent one retry, which the fix names, where a name that breaks Kova's pattern costs every reader. Swift's guidelines say the same without the count: "avoid abbreviations", then "embrace precedent".
- **A signature in `std` has the shape its family has.** The rules above choose a word; these choose the shape, so a module added later follows a rule, not whichever neighbour its author read (`lib/std/API.txt` lists every public name):
  1. **Constructors.** `T.new(…)` builds a value in memory and takes no `io`; `T.open(…, io) T!IoError` acquires an OS resource; a type made several ways names each by what it makes (`Response.text`, `Roots.system`); `T.parse(text)` reads text into a value; `T.from(x)` or `T.from_<source>(x)` converts.
  2. **Lookup.** `get(key)` returns `?V`; `at(key)` panics where `key` is missing. A getter is a noun, never `get_x`: `port()`, `pid()`.
  3. **Conversions.** On a number type they are calls on the type, `T.to_x(v)`, `T.from_x(v)` (`f64.to_bits`). A value read as another type is a noun: `s.bytes()`.
  4. **Predicates.** `is_` and an adjective for a property (`is_digit`); a bare verb for a relation (`contains`, `starts_with`); a past participle for a state reached (`cancelled`, `timed_out`).
  5. **Collections.** `put(key, value)` inserts or replaces by key; `add(x)` adds without a key; `push` and `pop` at a list's end; `insert_at` and `remove_at` by index; `remove(key) ?V`; `clear()`, `reserve(n)`, `len()`.
  6. **A capability is the last parameter**, named `io` (`cpu` for `std::Cpu`).
  7. **Streams.** `read(buf, io)`, `write(bytes, io)`, `read_all(limit, io)`, `read_line(longest, io)`. A writer that must end ends by `finish(io)`, which commits, or `discard()`.
  8. **Codecs.** One module per format, `encode(bytes) String` and `decode(text) List<u8>!std::DecodeError`.
  9. **Errors.** One `<Domain>Error` enum per domain, implementing `std::Error`, `std::Equality` and `std::Format`; anything over a stream fails with `std::IoError`.
  10. **Hashes.** A one-shot function, `crypto::sha256(bytes)`, beside a type for a stream of input: `Sha256.new()`, `->update(bytes)`, `.digest()`.
  11. **Parameter names.** `p` for a path, `bytes` read, `text`, `buf` to fill, `n` for a count; other words spelled out (`capacity`, not `cap`).
- **One module per byte encoding:** `std::hex`, `std::base64`, `std::base64url` and `std::base32`, each with `encode(bytes)` and `decode(text)`. The module names the format, as Go's packages do; an `encoding` parent or a method on bytes would hide the common pair behind prefixes or split it across types. RFC 4648 names base64url separately. See [Strings](strings.md#text-of-bytes) for the contracts.
- **`c` is the package's C declarations**, bound by `import c`, and no other module can take the name. A local or a function may (a module's name and a value's, below).
- **A function attached to a type is declared the way it is called.** What stands before the dot in the declaration stands before the dot in the call, and the parentheses hold the same arguments in both:

  | Declaration | Call |
  |---|---|
  | `fn Lru.new(cap: usize) Lru` | `Lru.new(64)`, on the type |
  | `fn (c: Lru).len() usize` | `c.len()`, on a value |
  | `fn (c: mut Lru)->put(key: u64, val: u64)` | `c->put(1, 2)`, on a value it may change |

  The value a function is declared on is a parameter like any other, with a name and a mode, and the first parameter of the function's type. Its bare type is a struct or enum declared in the same module. All three are named after the type, as `Lru.put`. A declaration on a `mut` value writes both `mut` and the arrow, as its call does.
- **A function whose first parameter is a struct or enum from its own module must be declared on that value.** So the shape of a call follows from the type of its first argument, and a caller never looks up how a function was declared: `fn area(r: Rect) u32` is an error that gives `fn (r: Rect).area() u32`. A function declared on a type may take a different type first, as `fn Line.new(from: Point, to: Point) Line`. For one that returns another struct or enum of the module, the fix's edit is still the declaration on the value, which reads best for what is computed from it, as `fn (s: Shape).bounds() Rect`; the fix names the declaration on the type it returns as the other way, for a function that builds that type, as a constructor or a table row's builder does, whose calls then read as building a `Line`. The rule looks at the bare type, so a first parameter of `?Cache`, `[]Job` or `List<Job>` leaves the function free, and so does a capability. An iterator follows the same rule ([Control flow](control-flow.md)).
- **An attached function with an operator's shape uses the operator form rather than a habit name.** Arithmetic-shaped `plus`, `minus`, `times` and `negated` are errors even if that operator hasn't been declared; the fix gives the operator declaration, as it does for Rust's `impl Add` and C++'s `operator+`. `Duration.scaled(k: f64)`, `BitMask.add` and `Rect.scaled` are allowed.
- **Comparison-shaped attachment names use operators too.** `eq` and `lt` aren't reserved, but attached `eq`, `lt`, `equals` and `less` with a comparison's shape get the same fix for `==` or `<` ([Expressions](expressions.md)).
- **A function that returns nothing has no return type.** One that may fail writes the error alone, `!IoError` ([Errors](errors.md)), so a function has one spelling. There is no `void`: C's `void*` is `AnyPtr` ([C ABI](c-abi.md)), and `void` written as a type is an error whose fix removes it or names `AnyPtr`.
- **A parameter can't be assigned to.** A function that needs a changed copy makes one: `var result = n`.
- **No extension methods.** `xs->push` resolves to the module that defines the type of `xs`. The built-in types (`String`, the numbers) count as `std`'s, and no other module attaches functions to them.
- **Importing runs nothing.** A file's top level holds declarations and constants only: no initialisation code and no mutable globals.
- **Imports are per file.** Each file imports the modules it names; an unused import is treated as an unused variable is. The imports come first in the file, and a module is imported once.
- **A constant is written `const MAX_CONNS: usize = 1000`, at the top level only.** Its type is always written, because nothing is inferred outside a function body. Its value is literals, operators and number conversions over literals, other constants and C's numbers (`c::SQLITE_BUSY`); it calls no function, because nothing runs at compile time. The one call it names is an empty `List`, `Map` or `Set`, `List<Entry>.new()`: that runs nothing and allocates nothing, so its value is fixed, as `""`'s is, and each use of the constant is a new empty value, as each use of a `String` constant is a string of its own. It is spelled `.new()`, as code writes an empty container everywhere else; `[]` is an array literal, and `List<Entry>.from([])` calls a function, so each is an error whose fix writes the `.new()`. The compiler works the value out as the program would, so an overflow or a division by zero doesn't compile. Its type is a number, `bool`, `String`, `std::Duration` (`const IDLE: std::Duration = 30s`), a plain-data struct or enum (below), or an array of one, or an empty `List`, `Map` or `Set` (`const NO_ENTRIES: List<Entry> = List<Entry>.new()`). Other containers, and a container inside a struct or an array constant, wait for a program that needs them. Inside a function a fixed value is a `let`.
- **A constant may hold a plain-data struct or an enum variant whose fields are constants**: `const ORIGIN: Point = Point{ x: 0, y: 0 }`, `const DEFAULT_OP: Op = Op.Add`, and arrays of them. An optional field of a struct or variant can be `null` or hold a constant value, written in the literal or given by its default. The whole type must still be plain data: a `?String` field rules it out even when the field is `null`. A constant itself cannot have an optional type. Clock points (`std::Instant` and `std::Timestamp`) cannot occur even inside a constant's type. With no globals, a constant is a module's only named value, and a struct of constants or a fixed array of variants is the commonest one a program wants; Rust's and Zig's constants hold them.
- **A constant never calls a function: a computed table is written out, and a test computes it.** The test builds the table at run time and compares it with the constant, so the formula sits beside the data for a reviewer, and a stale or hand-edited table fails. A library exported to C uses the table with no `main` and no run-time set-up. A call in a constant is an error naming both fixes: the literal pinned by a test, or the value built in `main` and passed down. An empty container's `.new()` is not such a call: it computes nothing, and Rust's `Vec::new()` is a `const fn` for the same reason. Evaluating calls at compile time needs an interpreter that runs as each target would, and the line between what it runs and what it refuses moves with `std`: whatever `std` implements in C or the runtime (allocation, formatting, `math::sin`, a hash seeded per process) needs a copy in the interpreter, matched to the target, or a refusal, so moving a `std` function into C would break constants that never named it. Few programs compute a table: `std`'s two CRC tables are the only ones in `std` and the dry runs.
- **A `var` is declared with its value, and so is a `let`, with one exception.** Nothing has a value by default. A `let` whose value depends on a branch is declared with its type alone and assigned once in each branch ([Control flow and forms](control-flow.md)).
- **No shadowing among values.** A local, a parameter or a `for` binding can't take a name already visible as a value: another local or parameter, or a function or constant of its module. A local may hold a function, so `rank(x)` beside a `let rank` would mean one of two declarations, and a hunk that cuts off the `let` shows the wrong one.
- **A module's name and a value's name may be the same: `::` tells them apart.** A module's name stands only before `::`, and a value's never does, so each token means one thing on any line, in a hunk too: `let path = path::clean(p)`, `let c = c::abs(x)`. This is Rust's rule. Go, Zig and Python reach a module with `.`, as a value, so there a local hides the module: Zig forbids it, Go has a linter for it. Adding or removing an import changes no other line, and a package named `config` or `db` takes no name from the code that imports it. Types are capitalised and can't meet a module's name.
- **A comment starts with `//` and runs to the end of the line.** The comment lines directly above a declaration are its documentation. There are no block comments.
- **Reserved words:** `fn`, `let`, `var`, `const`, `struct`, `enum`, `interface`, `implements`, `extends`, `import`, `pub`, `export`, `packed`, `indirect`, `unsafe`, `test`, `if`, `else`, `match`, `for`, `in`, `break`, `continue`, `return`, `try`, `lock`, `hold`, `taskgroup`, `spawn`, `iterator`, `yield`, `as`, `become`, `unreachable`, `panic`, `debug_print`, `mut`, `own`, `null`, `true`, `false` and `Self`. After `.` with no call, any word is a field's name, a reserved one too (C's `ev.in`, [C ABI](c-abi.md)).

What a reader can tell at a glance:

| You see | It is |
|---|---|
| `http::percent_encode(term)` | Function from an imported module |
| `http::Client` | Type from an imported module |
| `scan::MAX_DIGITS`, `MAX_CONNS` | Declared constant from an imported module or this module |
| `c::sqlite3_open(path, mut raw)`, `c::SQLITE_OK` | C function, type or constant, under its C name. Unchecked |
| `Lru`, `peek(src, pos)` | Type or function declared in this module |
| `String`, `List<u32>`, `Map<K, V>`, `Set<T>` | A built-in container |
| `Lru.new(64)` | Function attached to a type |
| `Op.Add`, `Expr.Num{ val: 1 }` | Enum variant |
| `Point{ x: 1, y: 2 }` | Struct value |
| `xs.len()`, `p.x` | Operation on, or field of, a value, which the call leaves unchanged |
| `xs->push(4)` | Operation that may change the value |
| `let b = a` | A copy when `a` is plain data, and a second name for `a` when it owns something: a read-only view, and `a` can't change while `b` is read |
| `let b = own a` | `a` given to `b`: `a` then can't be used again until it is given a new value |
| `name.clone()` | A deep copy, which may allocate |

Visibility:

`pub` is written before a function, a struct, an enum, an interface, a constant, a type alias or a struct's field. A type of another module is named after the module's last name, as `money::Price`, and so is a function, `money::total(…)`; a function attached to a type is reached through the type, `money::Price.of(2)` and `p.doubled()`. `std` follows the same rules: a function of `std` without `pub` is `std`'s own, callable from every module of `std` and from no program, as Go's `internal`.

| Written | Visible to |
|---|---|
| nothing | This module |
| `pub` | Other modules in the same package |
| `pub` in a module the manifest lists as public | Other packages |
| `export c fn`, `export c struct`, `export c const` | C callers, through the header the compiler emits. `export` and `pub` are independent, and so are `export` and `public`; `pub export c fn` is both. `c fn` and `c struct`, without `export`, are what C meets inside the package ([C ABI](c-abi.md)) |
| `export js fn` | JavaScript in a page, through the module the compiler is to write ([JavaScript](javascript.md)). Independent of `pub` and `public` too |

Fields:

- **A field with no `pub` is visible only inside its module.** A `pub` field is visible wherever the struct is, so one private field doesn't force a getter for every other.
- **A `pub` declaration can't expose a type without `pub`,** anywhere in a signature, a `pub` field or a `pub` constant: `pub fn make() Coin` with `struct Coin` doesn't compile. A caller would hold a value whose type it can't name; a type is hidden one way, `pub` with private fields. Rust rejects it too; Go allows it and its linters flag it. The same holds for an interface used as a constraint or after `extends`, which callers must be able to name; not after `implements`.
- **A struct literal names every field, in the order of the declaration.** Fields are evaluated left to right, so the formatter can't reorder them for the writer, and one value keeps one spelling. The error's fix keeps the order the values run in: where a field moves or changes a value that one written before it reads, as `re: own re` after `skip: re.group("skip")`, the values written first are bound to `let`s on the lines before, in the order written, and the literal gives those. All twenty struct literals in the dry run that could be matched to a declaration were written this way.
- **A `{` after a type-shaped name starts a literal only when a field name and `:` follow it.** No block can start that way, so `if op == Op.Add {` and `Expr.Num{ val: 1 }` need no rule from the writer. A struct with no fields is allowed, and its literal `Marker{}` takes parentheses inside the header of an `if`, a `for` or a `match`.
- **A field and a function attached to the same type can't share a name**, so `p.len` and `p.len()` never both exist.
- **A struct literal compiles wherever every field is visible.** Outside the module, one private field means callers use a function on the type.
- **A `pub` field can be read and, through a `var` or `mut`, written.** There is no read-only level. A type that must protect an invariant keeps the field private and offers functions.
- **Fields of an enum variant are always as visible as the enum**, because a `match` has to see them.

```rust
pub struct Response {
    pub status: u16,
    pub body: String,
    conn: Connection,  // no `pub`: only this module sees it
}
```

## Packages

- **The manifest is data, not code.** No build scripts, no install hooks.
- **A dependency is source.** A published package is identified by Git URL, version and content hash; a local package is read from its directory. No central registry is required.
- **No resolver and no lockfile.** Each Git dependency states the minimum version it needs; the build uses the highest minimum requested anywhere in the graph, one copy of each package (Go's minimal version selection). Every request counts, also one from a version of a package that lost to a higher one, so neither the order of the lines nor the order of reading changes the result. A dependency that asks for the package being built gets the one being built, as in Go.
- **A build has one major version of each package.** 0.x and 1.x count as one, since most young packages are 0.x. When the packages in a build ask for two, as `json` 1.5.0 and 2.0.0, it is an error that shows both lines, the way from the package being built to each, and the changes that bring them together. A higher version is chosen only among requests for its own major version, and only what the build uses is refused: a request for `json` 2.x from a version that lost is no error. This is stricter than Go, where v2 has another module path and a build may hold v1 and v2. With one copy there is one `Value` type, so what one package returns another can take, and one set of C symbols. Refusing two now and allowing them later breaks no build that works; the other way round would.
- **A prerelease is `X.Y.Z-alpha.N`, `X.Y.Z-beta.N` or `X.Y.Z-rc.N`**, with N a number from 0 up. It comes before the release it leads to, and prereleases of one release go by word, then by number: `2.0.0-beta.3`, `2.0.0-rc.9`, `2.0.0-rc.10`, `2.0.0`. It belongs to the major version of its numbers, so `json` 1.9.0 and 2.0.0-rc.1 don't build together. Every such version is valid [Semantic Versioning](https://semver.org), and every tool that follows it sorts them the same way: it compares words as text, and these three are in alphabetical order. Any other spelling is an error that gives the version meant: `rc1` for `rc.1`, `beta` for `beta.0`, another word, or `+build`, which Semantic Versioning leaves out of the order, so two tags would be one version.
- **A release may depend on a prerelease.** The build uses the version a line names, or a higher one that another package asks for, so a prerelease enters a build only where a manifest names one, and nothing drifts to it as a version range would.
- **An error says when the build moved a dependency.** When a package gets another 0.y than it asks for, 1.x for a 0.x, a prerelease for a release, or a local copy of another major version, the first error in its code names both versions, who asked for the higher one, and the ways out. The error may be in code the writer has never seen, and nothing at that line shows the cause. Any other move within a 0.y or a major version is left out: it seldom breaks anything, and the note would stand on unrelated errors. A build that succeeds says nothing.
- **A library ships a breaking change in one of two ways** that let its users move at their own pace: a public module for the new API in the old major version, as `json` 1.9 adding `json::v2`, so callers move one module at a time; or a package under a new name. A new major version alone is for a break its users can all make at once.
- **Fixed layout:** the manifest `kova.toml`, a `src/` directory beside it, optionally a `cmd/` directory of more programs, a `c.h` ([C ABI](c-abi.md)), a `js.js` with a directory `js/` ([JavaScript](javascript.md)), and tests in `.test.kova` files beside the code they test. A `.kova` file beside the manifest is an error.
- **A command reads nothing of the package's folder but its manifest, `src/`, `cmd/`, `c.h`, `js.js`, `js/` and `[c]` sources**, and rewrites nothing else. A script, a fixture or a copy of someone else's code beside them stays the writer's ([Targets](tooling.md#targets)).
- **The files directly in `src/` are the package's root module**, imported under the package's name. Each directory below is a module named by its path: in the package `pipeline`, `src/fetch/` is `pipeline::fetch`. A package imports its own modules the same way. A library's root module is always public, and `public` in the manifest lists the others.
- **A module's name is its directory's path, and no file declares it.** The root module's is the manifest's `name`, because a checkout's folder is named by whoever cloned it. A directory below `src/` whose name isn't lowercase `snake_case`, or is reserved, is an error that gives the rename. A directory named `testdata` is never a module: it holds the test data of the module it sits in ([Tests](tooling.md#tests)).
- **Each directory in `cmd/` is one more program, named after it**: `cmd/migrate/` builds `migrate`. It is one module, with its own `main`, tests, platform files and `testdata/`; a directory below it other than `testdata/` is an error, since code programs share belongs in `src/`. It imports what another package using this one could: the root and `public` modules, `pub` names only, plus the package's `[deps]` and `std`. The one exception is the package's own `kova_toml`, which no other package imports: a program prints its package's version. Its `import c` is the package's `c.h`, and the package's `[c]` is linked once. A program may take the package's name when the root module declares no `main`, so one name serves a library's import and its installed command, as in Go: `cmd/kmark/` in the package `kmark` builds `kmark`, and other packages import `kmark`. A C library's files, `libkmark.a`, `libkmark.so` and `kmark.h`, don't share that name. A root `main` beside `cmd/kmark/` is an error wherever the root module is read, since both would build `kmark`. Examples, tools and benchmarks are such programs, and `kova check` and `kova test` of the package cover them, so an example can't rot unseen.
- **A `.kova` file outside any package's `src/` and `cmd/` is a standalone program**, with its `.test.kova` beside it, importing `std` alone ([Targets](tooling.md#targets)). A program that needs a second file, a dependency or C is a package.
- **`kova.toml` holds a closed set of keys:** `name`, the root module's name; `version`, three numbers with no leading zeros, and for a prerelease a label; `public`, as `public = ["api", "api::v2"]`; the dependencies in `[deps]`; and the C libraries the build links and the C files it compiles in `[c]` and [per-target tables](#platform-differences) such as `[c.linux]` ([C ABI](c-abi.md#building-and-linking)). `[release]` takes `checks` ([Builds](build.md#release-settings)); [`targets`](#the-targets-line) lists the package's targets. Any other key is an error. A module can't be named `std`, `c`, `io`, `cpu` or `ptr`: only `std::ptr` is `ptr::`, the mark of an unchecked line ([Memory](memory.md)).
- **A package reads its own version as `kova_toml::VERSION`, after `import shop::kova_toml`.** The compiler makes this module from the manifest, for each package its own, so the version is written once. A program needs it for `--version`, a client for the name it gives a server. The import and the name both say which file the value is from, and one name has one value: `json::kova_toml` is json's. Any module of the package may import it, programs in `cmd/` included; other packages may not, and a library that offers its version has a `pub` constant for it. No package can have a directory `src/kova_toml/`. A new version may have everything checked and built again: it is seldom changed, and nothing then has to know who reads it.
- **A Git dependency is one line of `[deps]`: `json = { git = "…", version = "2.1.0", hash = "b3:…" }`.** It is fetched with git at the tag `v2.1.0`, the letter `v` and the version, as `v2.0.0-rc.1`, and the `kova.toml` there must give that version. `kova add` writes the line, hash included ([Commands](tooling.md#commands)); a line with no `hash` doesn't build, and the error's fix is `kova add`. The hash covers only what a build reads, so a change to a README leaves it alone. Two packages that fetch one package from two URLs don't build, so a fork is renamed. git fetches over https and ssh only, because a URL may come from a dependency's manifest and git can run a command named by one.
- **A local dependency is `json = { path = "../json" }`.** The path is relative to the manifest's folder and names a directory with its own `kova.toml` and `src/`. The key equals that package's `name`. A path line has no `git`, `version` or `hash`: every build reads the live files, without hashing or copying them into the dependency cache. Use it while developing packages side by side; publish a Git line instead.
- **Only the build's package and its local path dependencies can list paths.** A Git dependency's path line is an error: it would rely on directories on the author's machine. A circle of path lines is an error, and two local directories can't supply the same package name.
- **The local copy wins throughout the build.** When a name is reached by both path and Git, every requester uses the local copy, even a requester that lists a higher Git version or another major version. The build prints one line on standard error for each such package, which names the requests for another major version. The package being built answers requests for its name in the same way; for another major version the build prints a line too, because a program that uses both packages is refused until the requester moves. This tests a local change under everything that calls it, instead of testing two copies in isolation.
- **Errors name the dependency's files.** Fix local files where they are; for a Git dependency, use another version of it or of the dependency that brings it in. A circle of imports through a dependency is reported at the package's own import that leads into it.
- **Fetched sources live in one cache per machine**, shared by every worktree: `$XDG_CACHE_HOME/kova/deps/`, else `~/.cache/kova/deps/`, a directory per package keyed by its hash and its URL. With the hash alone, a line with the right hash and a wrong URL would build on a machine whose cache holds the hash and fail on one that doesn't. After one fetch a build needs no network. The cache is hashed again each build, and a package whose files changed there is fetched again; only a fetch that doesn't match the hash is an error. A release build skips automatic source rewrites in the package being built.
- **A package imports `std`, its own modules, and the root and `public` modules of each package its own `[deps]` lists.** A dependency of a dependency needs its own line, as Go and Cargo require. A module the dependency doesn't list in `public`, or a name without `pub`, doesn't compile.
- **A dependency is a library:** a `main` in its root module doesn't compile. Its `cmd/`, `testdata/` and test files aren't read or hashed, it isn't formatted, and its warnings aren't shown: they are its author's. Errors name its files by their local path, or by the fetched package and version, as `json@2.1.0/src/json.kova`.
- **A package whose root module declares `main` builds a program.** Any other package is a library; one with an `export c fn` is built as a C library too ([C ABI](c-abi.md)). What a package is comes from its code, never from a manifest key, and a library may be both: other packages use its `pub` names, and C its `export c fn`s. Programs in `cmd/` don't change what a package is.
- **A large standard library**, so there are few dependency choices to make.

```toml
name    = "weather"
version = "1.4.0"
public  = ["api", "units"]

[deps]
json = { git = "https://example.com/json", version = "2.1.0", hash = "b3:9f2c…" }
```

```
weather/
  kova.toml
  c.h                  only if the package calls C
  js.js                only if the package calls JavaScript
  vendor/stb.c         a [c] source, listed in kova.toml
  src/                 the root module `weather`: the library, and `main` if a program
    api/               weather::api, public because `public` lists it
      client.kova
      client.test.kova
      testdata/        files its tests read: never compiled
    units/
  cmd/
    migrate/           the program `migrate`: sees the public API and [deps]
    example_basic/
  kova-out/            what `kova build` wrote; ignores itself
```

## Platform differences

A package says which [targets](build.md#compilation) it is for in its [`targets` line](#the-targets-line). A build is one source tree and one target, and each target's program is an ordinary whole program. What a target selects is a whole input: a Kova file, a C source or a C library, never a part of a file.

- **Words in a file's name restrict it to those targets:** `backend.linux.kova`, `main.linux.macos.kova`, `syscall.linux-arm64.kova`. A word is an OS or an exact target, and several mean any of them. A file with none is compiled for every target. A word given twice, or one that matches none of the package's `targets`, is an error. Assembly is no Kova file but a `.S` file of `[c] sources`, called through `c.h` ([C ABI](c-abi.md#building-and-linking)).
- **There is no word for a family or an architecture alone.** `unix` would take in iOS, which can't start a process, and `fast.linux.arm64.kova` would read as both where it means either. The names are written out: `spawn.linux.macos.kova`, `fast.linux-arm64.macos-arm64.kova`.
- **`[c.linux]` and `[c.linux-arm64]` select C the same way.** Each takes `sources` and `libs`, added to `[c]`'s: the common ones, then the OS's, then the exact target's. A source selected twice for one target is an error. Fetching and hashing a package take in every table, whichever target is built. What differs inside a header stays C's `#if` in `c.h`.
- **For any one target, exactly one declaration of a name may apply.** There is no "more specific wins" and no fallback: two that apply are an error, and so is a name used where none does. The error names the target and the files that declare it for others. A command in `cmd/` with no file for a target isn't built there, and asking for it by name is an error.
- **A dotted part of a file's name is a known word or an error.** Between the name and `.kova` stand target words and then `test`: `backend.linux.test.kova`. A module's directory takes no dotted part. The words are the fewest: `linux`, `macos`, `windows`, `browser`, `android`, `ios`, and `os-arch` pairs; other toolchains' spellings (`amd64`, `darwin`) get an error that names Kova's. A word the compiler learns later can then never change what an existing file means, as Go's `_js` and `_ios` endings did when those targets arrived.
- **CPU features are not a file suffix.** The feature level is a planned release setting ([Build modes and checks](build.md#build-modes-and-checks)). Code uses the portable SIMD vector types ([Expressions](expressions.md#simd-vectors)), and the optimiser uses whatever the level allows.
- **There are no user-defined build flags.**
- **A target is named `os-arch`:** `linux-x86_64`, `macos-arm64`, `windows-x86_64`. What else a build is for (the C library, a CPU level) is chosen by the toolchain and seen only by `c.h`'s own `#if`.
- **`android-arm64`, `android-x86_64` and `ios-arm64` build [C libraries](c-abi.md#building-and-linking) for an app, not programs.** Android is not `linux`: a Linux file may assume glibc. iOS is not `macos`: a Mac program can launch children. `ios-arm64` covers both device and simulator. They use the same Kova files. With `import c`, even in a dependency or a test, Kova checks them twice: `c.h` can give a name different types on a device and in the simulator. Kova reports a shared error once and names the device or simulator for an error on just one. A fix has to work on both. Neither device nor simulator is a file word or a separate entry in `targets`.
- **On a Mac, Kova asks `xcrun` for the `iphoneos` and `iphonesimulator` SDKs separately.** If one is missing, Kova still checks the headers it can read without it and names the modules it skips for that SDK. With the SDK installed, a missing header is an error. On other systems the same rules apply as on a Mac with neither SDK.
- **The app controls its terminal and signals.** Neither mobile system provides a page, `tty::Terminal.open` or `std::Stop.on` to a Kova library. `Signal.number` reads a number without subscribing to anything. Android keeps `std::process` subject to the app's permissions. On iOS the whole group is unavailable, even `Pipe.open`, `pid`, `executable` and `find_program`.
- **A package that selects a file of `src/`, or any C, must have a [`targets` line](#the-targets-line)**, so that a target new to the compiler never picks code by itself. A test file or a program in `cmd/` may be selected without one: neither reaches a package that depends on this one, so a test for Linux doesn't close a library to other platforms.
- **Every check parses and formats all of the package's files**, then checks types and bodies for one target, and names the listed targets it didn't check.
- **`kova check` checks one target** (see [the `targets` line](#the-targets-line)). `kova check --all-targets --release` (planned) takes each listed target in turn, on the same source and without rewriting it, and fails if it had to skip a module, a missing SDK included. Only that certifies a package for its targets: a development check may write a type into a shared file that fits one target, and warns where an unreached body doesn't fit another.
- **A module that imports `c` is checked only for the targets whose headers the machine has.** A `c.h` that includes only the C compiler's own headers, which `kova` carries (`<stdint.h>`, `<stddef.h>`), and the package's reads for every target, with that target's C types. For Linux on another architecture `kova` carries the C library's headers too, those of the musl its executables for that target link, so a `c.h` that includes `<stdio.h>` or `<fcntl.h>` reads there; Linux's own (`<linux/…>`) aren't carried. One that includes a system header the machine lacks for another target leaves out of that target's check each module that imports its `c`, and each module that imports one left out, whose uses of it can't be checked. A note names the modules skipped for each other target, with the header or import why. The check never fails for that, with `--release` too: an error is the source's to fix, and a machine without another system's headers isn't. For the machine's own target a header not found is an error. So it is for `browser-wasm` and Windows, whose C headers any machine can have: those of the Emscripten SDK that the `emcc` on the `PATH` belongs to, and those of a MinGW-style Clang, such as llvm-mingw. The error says how to install it, and `kova` ships none. Android's are those of the user's NDK, r28 or later, read as for API 29. A package may list Android among other targets, and most machines have no NDK, so without one the check leaves modules out as above; the note says where it looked and how to get one. Once an NDK is found, a header it lacks is an error. So is an NDK that `ANDROID_NDK_HOME` or `ANDROID_NDK_ROOT` names and that is missing, incomplete or too old: the first nonempty value decides, and no other NDK takes its place. Otherwise the newest complete stable one counts, by `Pkg.Revision`, in `ndk/` of the SDK that `ANDROID_HOME`, else `ANDROID_SDK_ROOT`, names, or of the one where Android Studio puts it.
- **What another package can see is declared in a file for every target.** In a file for some targets, `pub` reaches the package's other modules only; `main`, tests, an `export c fn` and an `export js fn` may stand there, since no Kova package calls them. This gives a library's API one place to read and to change, not a proof that it is equal everywhere: a shared `[COUNT]u8` still follows a `COUNT` that differs. A type declared in such a file is an owner on every target (it moves; no derived `clone`, `==` or hash), so a type over it behaves the same everywhere, checked without the other targets' headers. A struct that holds a `c::` type gets the same rule ([C ABI](c-abi.md#a-c-handle)).
- **Each kind of difference has one place:** Kova code, a constant or a test in a file named for its targets, C sources and libraries in `[c.linux]`, what a C header declares under `#if` in `c.h`, a different program or edition in `cmd/`. A value per target is a constant in each file, `sep.linux.macos.kova` beside `sep.windows.kova`. A new target then meets "no declaration for this target", never an `else` taken in silence. `cfg!`, `#if`, `runtime.GOOS` and `builtin.os` are errors that name the files and the manifest line.
- **`usize` and `isize` are as wide as the target's pointer: 32 bits on `browser-wasm`, 64 on every other.** `u64` and `i64` are 64 bits everywhere. A `c.h` is read there as Emscripten's C compiler reads it ([C interop](c-abi.md)).
- **A function of `std` that a target lacks is declared there all the same, and is an error where it is used.** `std` marks each function that makes such a value or does such a thing with what it needs, as `#needs(files)` above `fs::FileReader.open`, and the compiler knows which targets lack that. The mark is a fact of the signature, so a body is still checked from signatures alone, `kova doc` shows it, and it doesn't change with an edit to a body. A type needs no mark: with no way to open a file, nothing holds a `FileReader`. A test of `std` follows what each public function calls and fails where a mark is missing, so a function can't be added that quietly doesn't work on a target. In the package itself every use is told. In a dependency a use counts only if the package leads to it, through calls, function values, interfaces and cleanup, and the error is on the package's line where that way begins: one function of a library that reads a file doesn't keep the rest of it out of a page. Cost: with dependencies, a check for such a target reads every body and keeps nothing for the next. A desktop lacks one thing, a page (`#needs(page)`), and pays that cost only for a program one of whose dependencies imports `std::browser`.
- **A size written in a package whose `targets` lists `browser-wasm` must fit 32 bits, whichever target is checked:** a literal, and arithmetic on literals. The fix is `usize.MAX` for a mark that means the last value, else `u64`. A value that a named constant or a conversion goes into is judged at the width of the target checked, since `usize.MAX - 1` is right at both. So are a number in a pattern and the amount of a shift. In a package with no `targets` line the same rule holds (planned): the package has not stated its targets.
- **A comparison is reported as always the same only if it is so at every width.** `n > 0xffff_ffff` is false for a `usize` of 32 bits and a needed guard for one of 64, so it is never reported. Nor is the `_` arm after `0..=0xffff_ffff`, which only 64 bits need.

```
src/poll/
  poll.kova               pub fn wait(…)        the API every caller uses
  backend.linux.kova      fn backend_wait(…)    compiled only for Linux
  backend.macos.kova      fn backend_wait(…)    compiled only for macOS
  backend.windows.kova    fn backend_wait(…)    compiled only for Windows
```

### The `targets` line

```toml
targets = ["linux-x86_64", "linux-arm64", "macos-arm64"]
```

- **It lists the targets the package is for, and no others.** With no line, a package has not stated them, which is not a claim of every target: most packages are written and tested on one machine, and a target that lacks something `std` has elsewhere would make such a claim false for packages nobody edited.
- **It lists `os-arch` pairs, never a wider word.** A list that grew with the compiler would make a new target fail packages nobody edited. In a package's own line an unknown name is an error that lists the valid ones, a name given twice is one, and so is an empty list. For another toolchain's spelling, such as `linux-amd64`, the fix is Kova's, `linux-x86_64`.
- **A command with no `--target` builds for its machine, if the package is for it.** Where the line leaves that out and names one target, the command takes that one, so a package for a single other platform is checked and built with no flag. `run` and `test` need a machine of the target, and say so. Where it names several, the command asks for `--target`: any choice would be a guess.
- **`--target` naming a target the line leaves out is an error at the line.** Whoever knows that the package works there adds it.
- **A dependency is for every target of the package that is built:** each that the package's line lists, or, with no line, the one it is built for. The error names the dependency and both lines, as they are written, on whichever machine it is found. The rule holds for a dependency of a dependency, but one dependency's line isn't compared with another's: a false claim there is its author's to fix, and stops no build that doesn't rely on it. A dependency with no line is accepted, since it says nothing to contradict.
- **In a dependency's line only the targets it covers count.** A name this `kova` doesn't know, a repeated name and an empty list are no errors there: they cover nothing. Otherwise a dependency that adds a new target would break every package that uses it on an older `kova`, though nothing they build changed. A misspelt name still shows, in the error for the target it should have covered. A value that isn't a list of strings is an error in any manifest. The same goes for a word in a dependency's file name or `[c]` table that its line lists: it selects nothing, and is never read as every target.
- **The line reaches no code.** Code can't read it; it only bounds which files and C a target may select.

## Costs accepted

- **A one-line platform difference still needs a file per platform.**
- **A package with platform files is edited to gain a target**, since `targets` lists pairs, and so is every package with a `targets` line that depends on it. Nothing checks the line's claim off the host but a check of each target.
- **Renaming a file can change where it is compiled**, and a copy under a plain name is for every target.
- **A dependency can't be for one target only.** It would change which versions are chosen, not just what is compiled. A package for that target holds it.
- **An unmaintained library can hold others back.** One that asks for an old major version of a package blocks a program that needs the new one until the program uses a `path` copy, and blocks a published library until it depends on a fork of the unmaintained one under a new name.
- **A breaking change from one 0.x version to the next, or to 1.x, arrives in a build without a word** when it still compiles.
- **A package can't offer optional features**, such as a build with and without TLS.
- **More tokens than the terse alternatives:** `for` loops in place of `map`, qualified enum variants in every match arm, `std::` on every type of `std` but the four built-in containers, `mut` on every argument a call may change, no field shorthand, `pub` on every field of a plain data struct.
- **Adding a private field to an all-public struct breaks every outside literal**, and a public field overlaps with a getter function.
- **Habits from other languages cost a retry:** lowercase constants, `HTTPClient`, a type argument on a call, a number passed where a wider one is expected, a reused name.
- **Constant names stand out even where their origin is obvious.** The extra visual weight buys a cue where it isn't.
- **No shadowing among values.** Adding a function or a constant to a module breaks every local of that name in the module, so two changes that each compile can fail once merged: a test helper `msg` added in one test file, a local `msg` in another.
- **A module and a value may share a name**, so a search for a bare `path` finds both (`path::` finds the module alone), and an editor's completion lists two `path` rows.
- **No type can be named `String`, `List`, `Map` or `Set`**, in any module, a library's included: a game's map is a `TileMap`.
- **The attached-function rule is the commonest first-draft slip**, made by five of six dry-run writers, and it names callbacks after a type, as in `Job.fetch` and `Event.handle`. Putting the module's type second avoids it.
- **A function whose first parameter is one of its module's types is declared on it, in a test file too,** where the type is often incidental: a test body run once per state is called `StateType.Follower.check_election()`.
- **A function declared on a value doesn't start with its type's name.** A search for `fn Point.` finds only the functions called on the type, and the function's own name sits further along the line the longer the type is, as in `fn (h: mut Heap<T>)->push(x: own T)`.
- **A constant can't be computed by a function**, so a lookup table is written out and pinned by a test that computes it, and a value made by calling functions is built in `main` and passed down.
- **No file-private scope.** Any file in a module can use the others' internals.
- **No code generation at build time.** Generated code is checked in or produced outside the build.

## Alternatives considered
- **A generic manifest name.** A name specific to the tool is easier for people and tools to recognise and can sit beside other ecosystems’ manifests.

| Idea | Why not |
|---|---|
| Refusing operator-shaped habit names only when the corresponding operator is absent | Adding or removing an operator would change whether a separate declaration compiles. The name and signature are enough to name the fix |
| A local Git repository and version tag as the only way to try local edits | Every edit would need a commit, tag and new hash; the build should read the working files |
| One copy of a package per major version, as Go and Cargo | Two `Value` types with one name, whose values don't mix, and C symbols defined twice; a program carries both copies |
| 0.3 and 0.4 as different major versions, as Cargo | Most young packages are 0.x, so refused builds would be routine |
| Any prerelease label Semantic Versioning allows | Its words sort as text: `rc10` before `rc9`, `RC.1` before `beta.1`, `experimental.1` after `beta.5` |
| `experimental` as a fourth prerelease word | `alpha` already means early, and sorting it first would contradict Semantic Versioning; a branch that may never ship is no point on the way to a release |
| Refusing a release that depends on a prerelease | It is common, and the exact version is named, so what is built doesn't change |
| `kova add` taking a prerelease when there is no release, as Go's `@latest` | A writer who gave no version would depend on unfinished code without being told; the refusal gives the command that takes it |
| A constant in `std` for the package's version | One name of `std` with another value in each package that reads it |
| `VERSION` in each root module, declared by nobody | Nothing in the source says where it comes from, and a module that the root imports can't read it: that is a circle |
| `shop::package` for the module of the version | `package` is a name that directories have |
| Go-style `replace` beside the dependency list | Two lines would describe one choice; a `path` line names where the build reads the package in one place |
| A file that declares its module's name, as Go's `package` clause, or a path attribute, as Rust's `#[path]` | Two names for one module, which Go lets drift apart from its folder |
| A program wherever a `main` is, as Go's `package main` in any folder | A reader can't tell which folders are programs without opening them; a fixed `cmd/` says it, and leaves every other folder the writer's |
| A program in `cmd/` that imports the package's private modules | An example would show calls no user can make; a tool that needs a module makes it public |
| Separate folders for examples, benchmarks and tools, as Cargo's `examples/`, `benches/` and `src/bin/` | Three names for one kind of thing, a program that uses the package |
| Importing types and functions as well as modules, as Rust's `use` and Python's `from` | A bare capitalised name should always be this module's or a built-in container, and a symbol keeps one spelling |
| A full module path in a call, as Rust's `std::fs::read(…)` | Two spellings of one call, where a symbol has one import path |
| One file per module, as Rust and Python | With no cycles between modules, recursive code would be forced into one huge file |
| `.` as the only separator, as Go, Zig and Python | `http.get()` and `resp.get()` look the same, and a local hides a module of its name |
| `::` everywhere, including after types, as Rust | Too dense |
| A type alias as a constant that holds a type, `const Scores = List<u32>`, as Zig | `const` doesn't tell the reader whether it names a value or a type; Kova spells its type declarations by kind (`struct`, `enum`, `type`) |
| A private constraint or superinterface to seal an interface's implementations, as Rust's sealed traits | The caller can't name the requirement; few programs need a sealed interface |
| Every type of `std`'s root bare, as Rust's prelude | About 30 names taken from every program, more with each `std` release, and a reader must know them all |
| Lowercase built-in containers, `string` and `list<T>`, or syntax, as Go's `map[K]V` | A lowercase built-in name is copied, and these move; `<` after a lowercase name is less-than; syntax grows the grammar and still needs a type name for `List<u32>.from([…])` |
| Lowercase constants, as Go and Zig | At a use they look like run-time values, and C exports would have to respell them |
| Shadowing a value's name, as Rust and Go | One name would mean two things in one function. Zig forbids it too |
| A local taking the name of a function declared in another file of its module, as Go allows | A hunk that cuts off the `let` still reads the name as the function; the error names a rename, a cheaper fix than a name with two meanings |
| Free functions qualified by module, `list.push(&xs, x)`, as C and Zig | Can't tell a module from a variable; the reader expects the operation on the value, and chains turn inside out |
| Functions declared inside the struct body | Forces all of a type's functions into one file; a declaration line no longer names its type |
| `impl` blocks, as Rust | Attached functions already do the job |
| Go's receiver syntax, `fn (c: mut Lru) put(…)` | The dot or arrow makes the declaration read as its call, and `fn Lru.new(…)` covers the function called on the type in the same shape |
| `self` as the mark of a function called on a value, `fn Point.manhattan(self) i32`, as Rust | The parentheses still differ from the call's by one; a fixed name; `mut self` would be a second way to write a parameter |
| Letting the author choose between `report(st, n)` and `st.report(n)`, as Rust and Go | Two spellings of one call: a caller would have to look up how each function was declared |
| Exempting test files or private helpers from the attached-function rule | A second rule, keyed to the kind of file, for a cost a port meets a few times in thousands of lines of tests |
| The word most of the six languages use for every `std` name: `List.append`, `Connection.connect`, `std::RwLock` | Each language's words follow its own grammar, so a vote per name gives a mix no writer can predict, and `append` would clash with `List`'s `append` of many |
| All fields always public, as Zig | A type couldn't protect its internals |
| Conditional blocks inside functions, as Rust's `cfg`, Odin's `when` and Zig's `if (builtin.os…)` | The untaken branch isn't checked; platform code is interleaved with shared code |
| An interface with one implementation per platform, chosen at run time | Dynamic dispatch for something known at compile time; every platform's code must link everywhere |
| A file-name ending the compiler doesn't know read as part of the name, or `_linux` as a target ending, as Go | A target added later silently changes what existing files mean |
| A line at the top of the file, `#on(linux, macos)`, or a table in the manifest | Neither shows in a directory, a diff's path or a test's name; a table also goes stale when a file moves |
| The same mark on one declaration | A second way to do one thing, and at the top of a file it would be read as the file's |
| The same written signature required of functions that stand in for each other | Equal text doesn't make equal types, and it refuses private helpers that only share a name |
| File suffixes for CPU features | The feature level is a property of the build, not of a file |
| One base64 module with an `Encoding` value | No caller selects the variant at run time; it lengthens every call and splits the codec convention |
| Constants computed by calling functions at compile time, as Rust's `const fn`, C++'s `constexpr`, Zig's `comptime` and D's CTFE | The interpreter must run as each target would and copy every `std` function implemented in C, and where it stops keeps moving: `const fn` and `constexpr` widened release after release, and D's and Zig's constants broke when a library function's body changed. Few programs compute a table, and a test that computes it keeps a written-out one honest |

### Not yet

- **A target constant, `target::os`, or `std::target`.** A `bool` with an `else` gives a new target a branch in silence, and an enum that gains a variant breaks every `match` on a compiler upgrade. Would come with a case a suffixed file can't meet.
- **Conditional blocks for a few lines**, or a mark on a declaration. Would come with ports that need the same locals or cleanup in many small branches, which a function per target handles badly.
- **How an assembly source is picked per architecture** beyond `[c.linux-arm64]`.
- **Two major versions of a package in one build.** Would come with a library author blocked by a dependency that doesn't move. An override in the manifest of the package being built wouldn't help them: it can't reach the programs that use their library.
- **Optional package features.** Would come with a library whose users need a build with and without a part, such as TLS.
- **A convention for generated files.** A generator is a Kova program run by hand, never by the build; its output is checked in, its first line names the program that made it, and a test compares it with what the generating function returns. With it, printing a plain-data value as the Kova literal that makes it, as a `std::Duration` already prints, so a generator is a few lines. Comes when a table too large to review by hand, or a second generated table, needs one. Templates that generate code are a separate question.

## Open questions

### Question 362: tests of a command that isn't built here (built as A, provisional)

`cmd/show/main.windows.kova` declares `fn main() {}`. What if `cmd/show/start.test.kova` declares `test "starts" {}` and we check on Linux?

- **A: error** (recommended) — write `start.windows.test.kova` too.
  + No test silently disappears. − The test has to repeat the command's targets.
- **B: skip** — leave `start.test.kova` as is and skip the entire command on Linux.
  + Less repetition. − A shared test can be lost when the last shared source file moves.

Why A: a test without target words says to run it everywhere. Evidence: `tests/cases/tooling/err_platform_files`.
Confidence: medium; lower if tests commonly apply to every variant of one command.
Easiest to reverse: A; accepting more names wouldn't require edits.

### Question 341: what follows a `>` decides type arguments too

After a lowercase name, `<` starts type arguments when every name in them is a type's. A constant spelled as a type, `N` (which `naming` refuses), made `both(a < N, N > b)` a call `a<N, N>` and a syntax error at `b` that hid the naming error behind it. Kova follows A until this is settled.
```kova
testing::expect(both(a < N, N > b))      // A: two comparisons; `N` has its naming error alone
testing::expect(both(a < N, N > b))      // B: type arguments, `expected ')', found 'b'`
```
- **A: an operand after the `>` makes them comparisons** (recommended) — a name, a number, a string, `-`, `!`; so does a `>` right after it, a shift
  + one error for one mistake, the one that names the fix  − the reader of `<` looks past the `>` too
- **B: whatever follows** — the names inside decide alone
  + a rule of the brackets only  − a misnamed constant gives a syntax error at a place that is right
Why A: nothing that names type arguments has an operand after them, so no program reads differently. C# decides the same way, by the token after the `>`; Go avoids the question with brackets, `f[int](x)`, and Rust with `::<>`.
Confidence: medium; a type-shaped value spelling the language allows would change it.
Easiest to reverse: either; B reads only one more case as a syntax error.

### Question 342: a field named as another language's word, `await`

A field may be named `await` (a JSON key is), and a C struct's `lock`, `spawn` or `await` is C's name. Were `x.await`, `x.lock` and `x.spawn` another language's habits whatever `x` is, each such field would be declared and never read. Kova follows A until this is settled.

```kova
pub struct Job {
    pub await: bool,          // {"await": true}
}
let w = job.await             // A: the field;  B: the declaration is refused
let n = fetch(2).await        // both: error[await], its fix removes `.await`
```
- **A: the type decides** (recommended) — after `.` with no call, the three are a field's name where the value's type has a member so named; the habit's error only where it has none
  + every field declared is read, C's included; the habit stays where it was  − the error needs the type, so an unreached function's is a warning until `--release`, as every error in a body is ([Build](build.md))
- **B: `await` a reserved word** — `struct Job { await: bool }` refused
  + one parser rule  − a key `await` needs a rename mark; C's `lock`, `spawn`, `await` stay unread, so A anyway
Why A: no name a declaration takes can be unreadable, and only A covers C's. Go: a word that isn't reserved is a name everywhere; Rust reserves `await`, and its field needs `r#await`.
Confidence: high; a habit word whose error would need more than the type would change it.
Easiest to reverse: A (B only adds a refusal).
