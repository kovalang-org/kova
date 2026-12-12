# Control flow and forms

Part of the [design brief](README.md). Related: [Tooling](tooling.md#tooling) (the formatter's layout), [Generics](generics.md) (callbacks), [Collections](collections.md) (the standard library), [Memory](memory.md) (moves, views).

Each job has one form, and the forms other languages use for it don't compile, each with an error that gives Kova's:

| Job | The one way | Excluded |
|---|---|---|
| Looping | `for`, in five shapes: `for {}`, `for cond {}`, `for let x = value {}`, `for x in xs {}`, `for i in a..<b {}`, plus `.reversed()` and `.chunks(n)` on runs | `for init; cond; step {}`, `while`, `while let`, iterator values and chains, an iteration protocol, `map`/`filter`/`reduce` |
| Walking a program's own type | An `iterator` declared on it, whose body gives each item with `yield`, named after `in`: `for x in r.oldest_first() {}`; a source that fails, changes or is stepped by hand is a position in a `for let` | Rust's `impl Iterator`, Python's `__iter__`, Go's `iter.Seq`, a bare `for x in r`, `yield from` |
| Branching | `if`, with `else if` and `else`, and exhaustive `match` (variant narrowing, `=> stmt` and `=> { … }` arms), as statements | An `if` or `match` that gives a value, `switch`, `case`, destructuring patterns, a ternary, fallthrough |
| Choosing a value | `a ?? b` for an optional; a `let` assigned once in each branch | A block that gives a value |
| Leaving when a value is absent or failed | A test in an `if` whose block leaves; `try` to pass an error up | `else` after a value, `if let`, `unwrap` |
| Boolean logic | `&&`, `\|\|`, `!x` | The words `and`, `or`, `not` |
| Converting a number | `T(x)` | Implicit widening, a cast operator |
| Reuse across types | Interfaces, as a parameter type or as the constraint on a type parameter | Overloading, macros, default arguments, inheritance, `impl` blocks |
| Callbacks | An anonymous function, `fn(a: User, b: User) bool { … }`, that reads the body around it borrowed for the call; a declared function's name | Closures that change what they capture, capture lists, nested function declarations, `\|a, b\| { … }` ([Generics](generics.md)) |
| Running a call on another task | `spawn f(args)` into a place, inside `taskgroup (io) { }` | `go`, `async` and `await`, a closure as the task's body ([Concurrency](concurrency.md)) |
| Work for each item, on tasks | A `for` loop that spawns | A `parallel for`, `for_each` functions |
| Trying again | A `for` loop | A `retry` function that takes the call |
| Creating a value | A literal where every field is visible, with `..` for fields that declare constant defaults; a function on the type otherwise | Zero values, calling the type, silent omission of defaulted fields, `..other` struct update |
| Building text | `${}` interpolation in a string literal | A format function with placeholders |
| Reaching the data in a `std::Mutex` | `lock m { }` to read, `lock mut m { }` to change; `m` is the data in the block | `lock()` and `unlock()` calls, guard values, a callback |
| Changing a place where it lies, through a name | `let slot = mut m.slots[i]` ([Memory](memory.md#names-for-places)); `for x in mut xs`; a narrowed variant's fields through the subject; a container that hands out a place, `tree->at(k).n += 1` | Rust's `let mut slot = …` (a copy there) and `&mut`, `match mut`, a pointer |
| Keeping a value for a stretch of code, for its drop | `hold try fs::Lock.open(p, io) { }` ([Memory](memory.md)) | A local named for its drop, `let _ = …`, `defer`, Python's `with`, C#'s `using` |

## Canonical forms

**Where two spellings mean the same, the compiler accepts one.**

- **A test for an error whose block only returns that error must be written `try f()`.** The plain guard straight after the binding, `if x.error != null { return x.error }`, doesn't compile. A wrap, `return E.V{ cause: x.error }`, stays written out: `try` never wraps ([Errors](errors.md#errors-and-absence)).
- **`return f()`, where `f` returns an error union, must be written `return try f()`.** Every call that can pass an error up then shows `try`. Returning a whole `T!E` local doesn't compile either.
- **A local chosen once by a branch is a `let`, not a `var` with a replaceable starting value.** The compiler rejects a redundant starting value when it can show that the branches assign the local once, before it is read, and that the starting value can be removed or made the final `else` without losing effects. See [A value that depends on a branch](#a-value-that-depends-on-a-branch).
- **`for true { }` must be written `for { }`.**

## Counting loops and ranges

- **`for i in a..<b` counts up by one, and the counter can't be changed in the body.** It has the type of the bounds, and is a `usize` when both are literals: a counter is nearly always an index or a length. A bound of a type parameter under `std::Integer` counts in that type ([Numeric constraints](expressions.md#numeric-constraints)).
- **The bounds are evaluated once, before the first pass.** A range whose start is past its end runs zero times, so a loop that pads to a width needs no `if` around it. A range may end at its type's largest value, `lo..=hi` with `hi` 255 in a `u8`, and stops there without overflow. An empty range of two literals doesn't compile, nor does `-3..<3`, which counts in `usize`: write `i32(-3)..<3`.
- **`.reversed()` walks a range, a slice, an array or a `List` backwards**: `for i in (a..<b).reversed() {`, `for x in xs.reversed() {`, `for x in mut xs.reversed() {`. It visits the same passes in the opposite order, `b - 1` down to `a`, and neither `0` nor `T.MAX` underflows or overflows. It stands only after `in`, and doesn't chain.
- **Two names on `.reversed()` don't compile.** Go's `slices.Backward` gives the slice index, `n - 1` down to `0`; Rust's `.rev().enumerate()` and Python's `enumerate(reversed(xs))` give the pass count, `0` up. Both are valid indices of `xs`, so either habit would compile silently with the other's meaning.
- **Every other step is a `var` and `for cond {}`** (or `xs.chunks(n)` for fixed-width runs). There is no three-part `for`, and no `;` anywhere in Kova.
- **A range is written `a..<b` (end excluded) or `a..=b` (end included).** A bare `a..b` doesn't compile: Rust and Zig exclude its end, Kotlin and Ruby include it. A slice with no end, `xs[a..]`, is the one place a range has a single bound.
- **A range is syntax, not a value.** It appears after `in`, in patterns and inside index brackets.

```rust
for i in 0..<n { … }                 // counting up by one
for i in (0..<n).reversed() { … }    // n - 1 down to 0, no underflow
for x in mut xs.reversed() { … }     // writable items, backwards
var k: usize = hi
for k > 1 { …; k = k >> 1 }          // any other step
```

## Locals

- **A local is declared with `let`, or with `var` if its own storage changes**: `let found: ?std::Handle<Entry> = c.index.get(key)`, `var total: u64 = 0`. Every declaration starts with one of the two words, so the left edge of a line says whether it declares a name.
- **`let`, `var` and `mut` stay orthogonal.** `let` binds a name once, deeply immutable unless its type carries `mut`; `var` is the function's own mutable storage; `mut` opens storage another name owns for writing: a parameter, a loop's item, a call's argument, or a writable `let` (`let slot: mut Slot = mut m.slots[i]`, [Memory](memory.md#names-for-places)). `let mut x = v` doesn't compile, and the error gives `var x = v`.
- **`var` and not `mut`**: read side by side, the two spellings tell the reader the same, so the writer's habit decides, and `var` is what Go, Zig and Swift write.

## Statements and blocks

- **A block holds statements, one to a line, and has no value.** An `if` gives no value either, nor does a `match`.
- **An expression can be a statement only if it is a call.** A line such as `n == 7` computes a value nobody uses, and doesn't compile.
- **A newline ends a statement unless a `(`, `[` or `{` is open.** There are no semicolons. A long expression is wrapped in parentheses, where it can break anywhere, or has a part named with `let`.
- **There is no ternary.** `c ? a : b` doesn't compile, and the error rewrites it as a `let` assigned in each branch. `?` and `:` already mean an optional type and a field's type.
- **A statement takes parentheses only around a list it is given, as a call's arguments**: `fn f(…) {`, `taskgroup (io) {`, `panic(…)`. A statement whose word acts on what follows takes it bare, as a verb its object: `if`, `for`, `match`, `lock`, `hold`, `return`, `spawn`. So `lock mut m {` and `hold try f() {`, not `lock(mut m) {`.
- **Every body of an `if`, an `else` or a `for` is a block in braces.** `if (n == 0) return 1` and a body after Python's `:` don't compile.
- **`else` is on the line of the `}` before it, and `{` is on the line of its condition**, because a newline ends a statement.
- **A block is a scope.** Two blocks that aren't nested may each declare a local of the same name, and a name may be declared again after its block has ended.
- **`return`, `break`, `continue` and `panic(…)` are statements**, each on a line of its own, or as the lone inline statement of a `match` arm (`Op.Add => return 1`). None stands after `else` or inside an expression.
- **A function returns on every path** when its last statement is a `return`, a `panic(…)`, an `if` with an `else` whose every block does, an exhaustive `match` whose every reachable arm does, a `lock`, `hold` or `taskgroup` whose block does, or a `for { }` that no `break` leaves. A statement after one of these is unreachable code, a warning ([Tooling](tooling.md#tooling)).

### A value that depends on a branch

- **A `let` may be declared with its type and no value, and is then assigned once in each branch** of an `if` or `match`, or inside a `lock`, `hold` or `taskgroup`. Every path that reaches a read has assigned it exactly once; a path that leaves needn't. It is still a `let`: a second assignment, or one inside a loop the `let` is outside of, doesn't compile; and its assignment gives it a value as a `let`'s value line does, so `s = msg` names the place, a read-only view of it ([Memory](memory.md#names-for-places)), and `s = own msg` takes it.
- **Leave out a starting value that would always be overwritten.** If an `if` without an `else` only overrides a default, put that default in the final `else` instead. Then only the selected value is computed; for example, a clone or interpolation used as the default need not allocate on the other path.
- **Keep `var` when the code actually changes a value.** A clamp tests the starting value, a self-update reads it, and a later assignment or writable borrow needs mutable storage. Keep the starting value before the selection if evaluating it can do I/O or fail a check, or if its inputs may change before the selection. An ordinary call is not assumed to be effect-free just because it takes no `mut` parameter or capability.
- **A `let` without a value is only for assignment across these blocks.** When the assignment is in the same block as the declaration, give the `let` its value at the declaration.

A field behind an optional uses the same test and once-assigned `let`, not optional chaining:

```rust
fn (s: Shelf).right_size() u8 {
    let size: u8
    if s.right == null {
        size = 0
    } else {
        size = s.right.size
    }
    return size
}
```

When the optional already holds the wanted value, a default stays `counts.get(word) ?? 0`. When absence means leaving, `if s.right == null { return }` narrows the code that follows.

## Leaving a loop

- **`break` leaves the nearest loop and `continue` starts its next pass, also from inside a `match`.** Neither leaves just the `match`, and an arm needs no `break` at its end.
- **There are no loop labels.** Leaving two loops at once is rare, and a nest that does is a function that returns, as in Python.
- **A `for { }` with no `break` of its own never reaches the line after it.** A function that ends in one returns on every path, with no `panic(…)` after the loop. Ten functions in the dry run end this way.

## Loops over items

- **What follows `in` is a range, a slice, an array, a `List`, `xs.chunks(n)`, `xs.reversed()`, or a call of an iterator** (below), a program's or `std`'s: a map's `m.entries()`, a string's `s.lines()`, `s.split(sep)` and `s.words()` ([Strings](strings.md)), `utf8::code_points(s)`, `path::ancestors(p)`. None of these is a value: anywhere but after `in` they don't compile.
- **There is no iteration interface.** An iterator would be a struct that holds a borrow of its collection, which can't exist, and an interface for one would need associated types.
- **`for x in xs` gives the items of a run: a list, a slice, an array or a range.** `x` is a read-only view of each in turn, or a copy if it is a primitive.
- **`xs` is read once, before the first pass, and can't be changed in the body**: the loop reads the items where they lie. A list that nothing names, as `for x in f()`, lives until the loop ends. A body that must change the list counts its indices, `for i in 0..<xs.len()`.
- **Two names give the position first: `for i, x in xs`, `i` a `usize`.** Of 22 languages looked at, 14 put a list's index first (Go, Python, Rust, Swift, PHP, Lua…); the value-first ones are callbacks (JavaScript's `forEach`, Ruby's `each_with_index`), Zig and Odin. Four agents writing loops in a language they hadn't seen all wrote the position first. An index alone stays `for i in 0..<xs.len()`, and `for _, x in xs` is `for x in xs`.
- **The second of two names over a list can't be `i`, `j`, `idx` or `index`.** It catches Zig's and Odin's `|x, i|`, which over a `List<usize>` would compile silently. Two names of a position, as `for i, j in perm`, are rejected in both orders, for the same reason; the item is renamed, `for i, x in perm`.
- **A map is walked by its entries, `for e in m.entries()`, each `e.key` and `e.value`; a set by `for x in s.items()`.** A container walked by key names its walk, as every type but a run of items does. The field names say which part is which, where two loop names leave the order to habit: 19 of the 22 languages put the key first, and one name over a map gives the pairs, the keys or the values depending on the language, so a writer used to another gets the wrong part, silently where keys and values have one type. `for i, e in m.entries()` counts the passes, as on any iterator.
- **`m.entries()` gives a `Map`'s entries in the order the keys were put, removals included**, and `s.items()` a `Set`'s in the order they were added. An unspecified order would differ between runs under a seeded hash, and a sorted one is a tree's. `m` can't change in the body; a change waits for after the loop.
- **`for x in mut xs` makes `x` a writable place in `xs`** (`for i, x in mut xs` with its index): `mut` stands before the place borrowed, as everywhere else ([Memory](memory.md#names-for-places)). It is the way to change every item in place; an index loop would bring back the index arithmetic and a bounds check on each step. The item is written whole as `x.* = v`, and is never moved out. Rust's `for mut x in xs`, a changeable copy there, doesn't compile.
- **`for part in xs.chunks(n)` gives a run in slices of `n` items**, the last shorter, and `for part in mut xs.chunks(n)` makes each writable: it is how a list is split between tasks ([Concurrency](concurrency.md)). `n` is a `usize`, read once; an `n` of 0 panics, as Go's `slices.Chunk` does. A run of items has no position, so it takes one name.
- **`[]` takes a position or a range in a run of items; a key is never in brackets.** A run is a range, an array, a slice, or a `List`, read as its slice. A keyed collection, such as a `Map`, a `Set`, a `std::HandleMap` or a program's own, reaches an item by name, `c.at(k)`, `c->at(k)`, `c.get(k)` ([Collections](collections.md#the-standard-library)), and names its walk with an iterator. So `[]` has one meaning on every line, a position, and being in `std` gives a type no syntax a program's type can't have. In a reading test (18 LLM readers, three spellings, Go, Rust and TypeScript readers), the readers stated this rule as "lists and slices" and found planted bugs as often as in the other spellings. Go's and Python's `m[k] = v` is `m->put(k, v)`. On a `String`, `s[i]` reads a byte, and `s[a..<b]` gives a text view; a string still names its walk explicitly ([Strings](strings.md)).

### Pull loops

- **`for let x = value { … }` works `value` out before every pass, and the loop ends where it is null.** It means exactly `for {`, `let x = value`, `if x == null { break }`, then the body, and is checked as that loop: `value` is worked out again after a `continue`, and not after a `break`. It is the loop that reads until the end, pops until empty or receives until every sender is gone: Rust's `while let Some(x) = it.next()`, Zig's `while (it.next()) |x|`, Go's `for sc.Scan()`. About 80 loops of the dry run were this six-line pattern.
- **`value` is a `?T`, or a `?T!E` behind `try`, and `x` is a `let` of type `T`**, new each pass, never null in the body, and seen nowhere after the loop. A failed read leaves the function, as any `try` does ([Errors](errors.md)). `for let e = mut tree->next(mut at) {` makes `x` a writable place a call hands out ([Memory](memory.md#names-for-places)).
- **`x` follows a `let`'s rules**, so once its last read in the pass is behind, the body may change what it pulls from: a worklist pushes onto the list it pops from.
- **`for let _ = value` doesn't compile**: a null test alone is `for value != null { }`.
- **The loop written out, a bind, a null test and a `break`, doesn't compile where `for let` says the same.** The fix is the `for let` head.

## Iterators

- **A program's own type is walked by an iterator it declares**: `iterator (c: C).name(params) Item in c { … }`, a function's header with `iterator` for `fn`, whose body gives each item with `yield v`, and which a `for` names after `in`: `for x in c.name(args) {`. A reader sees the walk as straight-line code with its state in locals, and the loop's line says which walk runs. Python, C# and Go give a walk this body, and writers prefer it: of the declarations a survey of 60 repositories read, a body that yields beat a type that steps 718 to 17 (Python), 485 to 32 (C#), 193 to 98 (Go).
- **The head is a function's.** On a value, `iterator (c: C).name(params)`; on the type, `iterator C.name(params)`; or free, `iterator name(params) Item [in p]`, as `std`'s `path::ancestors(p: String) String in p`. `pub`, generics and `in p` work as on a function. Its parameters are read-only, because the loop holds them to its end. `Item` is, with `in c`, a view of `c`; without it, a value the loop's pass owns.
- **An iterator can't fail.** `Item!E` and `try` in its body don't compile: its loop has no error to receive, so the error is handled inside, or the walk is a function giving `?T!E` in a `for let`.
- **`yield v` gives the loop one item, and every local live at the `yield` keeps its value until the loop's body returns.** A bare `return`, or the body's end, ends the walk; `return v` doesn't compile. An iterator may yield a null item, `yield null` in an iterator of `?T` items, so each slot stays visible, where `for let` stops at null.
- **`yield` can't stand inside `lock`, `hold` or `taskgroup`**: the loop's body would run while the block holds its mutex, its value or its tasks. The iterator copies out what the item needs and yields after the `}`.
- **An iterator is used only after `in`.** It is no value: `let it = c.name()`, an argument, and a function value `C.name` don't compile. `for i, x in c.name()` counts the passes from 0, `i` kept by the loop, not the iterator; the two names are never a pair the iterator yields, and a map-like walk yields one item with `.key` and `.value`. An interface has no iterator member, since an iterator takes a loop body, not just arguments, and C can't call one.
- **The loop works out the receiver and the arguments once, and holds them, read-only, to its end.** In the body, `break`, `continue`, `return` and `try` mean what they mean in any loop. An exit drops the iterator's live locals, and its statements after that `yield` never run.
- **An iterator may have a writable twin.** `#also_mut` on `iterator (m: Map<K, V>).values() V in m { … }` also declares `->values()`, yielding `mut V in m`, under a function's twin rule ([Collections](collections.md#the-standard-library)): the compiler checks the same body again with the receiver writable. It is looped `for v in mut m->values() { v.* *= 2 }`, and is as sound as `for x in mut xs`: while the body runs, the iterator waits at its `yield` and nothing else reaches `m`. Without it, a `Map` or a program's container could change every item only by collecting its keys first, then a lookup each. `std` gives `Map` and `std::HandleMap` a `values()` twin and no `entries()` twin, whose body could write a key.
- **An iterator may loop over another and yield inside, and over itself**: a tree built with `indirect` is walked by an iterator that recurses into each child. A loop whose whole body is `yield x` of its own item hands the inner iterator the outer loop's body, so an item costs one call at any depth; a loop that does more, `for v in a.signed() { yield -v }`, costs a call for each level an item passes up, as a generator's `yield` in a loop does in Python or C#. Each level is a frame of the stack, as in a recursive function.
- **What isn't walked by an iterator steps a position.** A source that fails, changes as it is walked, or is stepped by hand (a reader, a worklist, two maps merged side by side) is a position of plain data and a function that steps it, giving `?V in c`, null past the end, in a `for let`: Go's `for rows.Next()`. A type may have both.
- **`for x in c` on a program's type doesn't compile, even if it has one iterator.** The call names the walk instead of invoking a protocol a reader has to find. `std` and a program use one form: `std`'s string and path walks are iterators written in Kova. Two `std` forms stay the compiler's: `xs.chunks(n)`, whose writable runs `spawn` may change at once because the compiler knows they don't overlap, which no declaration states; and `.reversed()`, which hands out places in a run without a declaration and without an iterator's call per item in a development build.

```rust
for px in mut image.pixels {  // each item changed in place, no index
    px.* = px / 2
}

iterator (r: Ring<T>).oldest_first() T in r {  // slots: List<?T>
    for i in 0..<r.count {
        let x = r.slots[(r.head + i) % r.slots.len()]
        if x == null {
            return
        }
        yield x
    }
}

for x in r.oldest_first() {
    total += x
}

for let line = try input->read_line(4096, io) {
    counts->add(own line)
}

iterator (t: Tree).entries() Node in t       // a plain walk: `for n in t.entries()`
fn (t: Tree).first() Cursor                  // a walk the caller steps
fn (t: Tree).next(pos: mut Cursor) ?Node in t

var pb = b.first()  // two trees side by side: `b` stepped from the loop over `a`
for x in a.entries() {
    let y = b.next(mut pb)
    …
}
```

## `match` and patterns

- **A `match` is an exhaustive, disjoint selection statement, never an expression.** It evaluates its subject once and runs one arm. `let x = match …` doesn't compile: declare a `let` before it and assign in the arms, or return from each arm. One statement form grows from a one-line arm to a block without being rewritten into another construct, and every result names where it goes.
- **Patterns name values and bind nothing:** a literal (number, character, string), a range of literals or constants (`a..<b`, `a..=b`), a constant, a qualified variant (`Enum.Variant`), `null` on an optional, or `_`. A pattern never declares a variable, destructures fields, nests another pattern or takes a guard: the `if` goes inside the arm.
- **A `match` covers every value, and the compiler checks it.** On an enum that is every variant or a `_`; on a number, ranges that cover the whole type, so `0..=127` and `128..=255` cover a `u8` with no default. A default that could only panic would hide a real gap when the ranges are edited later.
- **Explicit patterns never overlap, and `_` is last.** No value is in two patterns, in separate arms or grouped in one, so explicit arms never depend on their order. `_` stands for every uncovered non-null value and nothing follows its arm. A `_` once every value is covered is an unreachable-arm warning.
- **A range in a pattern has two bounds, each a literal or a constant, and more than one value.** A wide type is covered with `T.MIN` and `T.MAX`, as in `1..=i64.MAX`, or with `_`.
- **A bare lowercase name in a pattern is always a constant**, as `status_ok => …`, of the type matched.
- **A `match` on a `String` compares bytes**, as `==` does: no case folding, no normalization. Its patterns are string literals with no `${}` and constants, and it always needs a `_`. A range of strings doesn't compile: byte order isn't the alphabetical order a reader expects past ASCII.
- **A `match` on a `bool`, a float or a `??T` doesn't compile.** A `bool` takes `if`.
- **A `match` on an optional names `null`**, in its own arm before `_` or grouped last as `null, _ =>`. `_` never covers `null`, so turning `T` into `?T`, or a `match r.error` that forgets success, is a coverage error rather than a silent route into `_`. On `r.error` of a `T!E`, `r` holds its value in the `null` arm and its error in the others.
- **A `match` on an optional whose only arms are `null` and `_` doesn't compile**: it matches no value of `T`, and is `if x == null`. A `match` with one variant or constant and `_` stays: an enum without `std::Equality` can't be tested with `==`.
- **Variant narrowing replaces destructuring and `match mut`.** An arm whose sole pattern is one `Enum.Variant` narrows the subject to that variant for the arm, and the variant's fields are read, moved with `own`, and written through the subject as ordinary fields: `t.val += by`, `keep(own end.wire)`. Enum variants narrow as optionals and error unions do ([Errors](errors.md#errors-and-absence)), and in `std` and the dry run most bound fields only repeated `name: name`. The rules start strict, to loosen later without breaking code:
  - the subject is a local, a parameter, a writable view, or a field path from one; a call or `xs[i]` whose payload an arm reads is bound with `let` first;
  - the narrowing ends at the arm's end, or where the subject is assigned or borrowed whole with `mut` or `->`; borrowing a field keeps it, since the callee can't change the variant;
  - a grouped arm and `_` read no payload.
- **An arm is `Patterns => stmt` or `Patterns => { … }`, and `=> {}` does nothing.** The inline statement is a simple one (an assignment, a call, `return`, `break`, `continue`, `panic(…)`); an `if`, a `for` or two statements take braces. Alternatives are separated by commas. There is no `case`, no `:`, no fallthrough and no `pass`. Most arms in `std` and the dry run are one statement, and stay one line.
- **An enum has at least one variant, and doesn't convert to a number.** A variant with no fields is written without braces.
- **There is no `if let`.** A test for one variant is a `match` with a `_ => {}` arm.
- **`_` discards.** As a pattern it matches every uncovered non-null value; as a loop variable or a parameter's name it binds nothing. `let _ = f()` doesn't compile: `f()` on a line of its own already drops the result. Where an expression is expected, `_` is the typed hole ([Errors](errors.md#errors-and-absence)).

```rust
match op {
    Op.Add, Op.Sub => return 1
    Op.Mul, Op.Div => return 2
}

fn (t: mut Tree)->bump(by: i64) {
    match t {
        Tree.Leaf => t.val += by
        Tree.Node => {
            for kid in mut t.kids {
                kid->bump(by)
            }
        }
        Tree.Empty => {}
    }
}
```

## Struct field defaults

- **A struct field may declare a constant default**: `head_time: std::Duration = 10s,`. The default sits on the field it describes, where a reader of the `struct` sees it.
- **A default is any constant value of the field's type** ([`const`](modules.md)), a struct or variant literal with constant fields or a present optional included. It can't call a function, allocate or do I/O (an empty container's `.new()` does none of these, below). With `idle: ?std::Duration = 30s,` the timeout is on by default and a caller writes `idle: null` to turn it off, with no sentinel like Go's `ReadTimeout: 0`.
- **An empty `List`, `Map` or `Set` is a constant, so it is a default**: `entries: List<Entry> = List<Entry>.new(),`. It allocates nothing, and each literal that takes it with `..` gets an empty container of its own. A message type built in dozens of places, most of them with no entries, then reads as Go's `pb.Message{From: 1}` does: `Message{ from: 1, .. }`, not a `.new()` per field at every literal. `[]` there is an array literal and `List<Entry>.from([])` a call: each is an error whose fix writes `List<Entry>.new()`.
- **A literal that omits defaulted fields ends with `..`**: `http::Limits{ .. }`, `http::Limits{ grace: 30s, .. }`. Nothing is filled in unseen: `..` marks in a diff that fields take their defaults, and a literal without it stays exhaustive when a defaulted field is added. A field with no default is required even with `..`, and `..` with nothing to fill doesn't compile.
- **A private field's default serves only its module**: it never lets outside code build the struct with `T{ .. }`.
- **Options structs declare defaults instead of constructors.** `std`'s, such as `http::Limits`, have no `.standard()` or `.zero()`: `Limits{ grace: 30s, .. }` is the one way.

```rust
struct Limits {
    head_time: std::Duration = 10s,
    grace: std::Duration = 10s,
    head_size: usize = 65536,
}

http::serve(mut listener, routes, app, http::Limits{ grace: 30s, .. }, shutdown, http::report_faults_to_stderr, io)

struct Message {
    from: u64,
    entries: List<Entry> = List<Entry>.new(),
    peers: Set<u64> = Set<u64>.new(),
}

var m = Message{ from: 1, .. }
m.entries->push(entry)
```

## Shorthand

**Shorthand stays only where it removes a class of mistake**: `x += 1` (the long form repeats the target), `for x in xs` (no index arithmetic, no bounds check), `for i in a..<b` and `.reversed()` (no unsigned underflow, no off-by-one, no overflow at `T.MAX`, no `continue` skipping the step), `try`. Field shorthand such as `Num{ val }`, `x++` and default arguments go.

The standard library's one way per job is in [The standard library](collections.md#the-standard-library). `become` is a reserved word, held for an explicit tail call ([Not yet](#not-yet)). `lock`, `taskgroup` and `spawn` are keywords ([Concurrency](concurrency.md)).

## Costs accepted

- **Five shapes of `for`**, plus `.chunks(n)` and `.reversed()` on runs and their writable forms.
- **Loop names are checked against habit.** A map loop names its key and value as fields, and the second of two names can't read as a position, so a list of indices looped with its index renames the item: `for i, x in perm`.
- **`std`'s runs are special to the compiler in a `for`.** A program's container names one of its iterators after `in`, where a `List` is written bare, and one stepped by hand takes two lines, the position and a `for let`.
- **A position is a `var` the body can reach**, and one container's position given to another compiles.
- **The body of a `for let` may change what it pulls from between pulls.** A worklist needs that; in a traversal it is a bug the compiler doesn't see.
- **`var` + `for cond` can hang on a step forgotten before a `continue`**, and its counter stays in scope after the loop. About 1.5% of loops in Go's standard library step this way.
- **A compound reversed bound nests parentheses**, as `((a + b)..<n).reversed()`.
- **A long condition or a chain of calls needs parentheses before it can break across lines.**
- **An exit from a loop over an iterator skips the iterator's code after that `yield`**, so a count or a log line the iterator keeps after one is lost on a `break`. Python's generators run `finally` on close; Kova has no `defer` to put it in.
- **An iterator is a declaration kind of its own, with two reserved words**, for 2–18% of loops: a function can't give a loop its items without a value that holds a borrow.
- **A development build calls the loop's body through a pointer at each item**: on a hand-written lowering, 0.38× a position stepped by hand. A release build inlines both: 1.00–1.09× a hand-stepped position on a ring, 0.86–1.15× the runtime's `lines` and `split`.
- **A recursive iterator whose loop does more than `yield x` costs a call a level on each item**: a chain 10^4 deep took about 1 ns an item with the body handed down and 22,000 ns without. A walk that must change items deep in a tree yields them unchanged and lets the loop's body change them.
- **A guard is three lines, and every unwrap is a guard**, because a block always breaks and nothing leaves on the line of a `let`. By estimate that adds about 400 lines to the dry run's 2,543.
- **A value that depends on a condition is six lines**: the `let`, and an `if` and an `else` that each assign it. The dry run has about ten.
- **`match` reads as an expression to a Rust writer.** The habit costs a retry and never a wrong program.
- **Inline arms put exits mid-line, and growing a one-statement arm to two wraps it in braces**, a four-line diff.
- **Variant narrowing gives up the check that adding a field to a variant breaks every `match`** (adding a variant still does), and a field is read at its use, so keeping its value across a change to the subject takes a `let`. A subject that is a call takes a `let` first.
- **`_` on an optional excludes `null`**, a rule of Kova's own whose habit mismatch is a one-shot compile error.
- **A guard followed by a `return` overlaps with an `else`**: `if c { return a }` then `return b`, and `if c { return a } else { return b }`, both compile.
- **Two names of one number overlap in patterns.** `c::EAGAIN` and `c::EWOULDBLOCK` are both 11 on Linux, so two arms of them don't compile there, and the test goes before the `match` ([C ABI](c-abi.md)).
- **A special case inside a range splits the range**: `404` among the client errors is `400..=403`, `404` and `405..=499`, the two ranges sharing an arm.
- **`return try f()` unwraps a result only to wrap it again**, so that every call that can fail shows `try`.
- **A struct literal has two spellings when a field is given its own default**, `Stats{ nulls: 0, .. }` beside `Stats{ .. }`.

## Alternatives considered

| Idea | Why not |
|---|---|
| An iteration protocol: `for x in c` on any type, Rust's `IntoIterator`, Python's `__iter__`, or a bare `for` that picks a type's sole iterator | It is the one `for` that runs code a reader has to find; cold readers gave it the lowest confidence of any form. It needs a rule for which functions qualify, or associated types |
| Iterator values, as in Rust and TypeScript | An iterator is a struct that holds a borrow of its collection, which can't exist ([Deferred](#deferred-until-a-program-needs-it)) |
| An iterator written as one step, a `next` the loop calls | Writers pick the body that yields (Python 718 to 17, C# 485 to 32, Go 193 to 98), and a step's state is plain data, so a tree built with `indirect` can't be walked by one |
| A callback as the way to walk a type, `tree.walk(visit)` | `break`, `try` and an early `return` don't work from inside a callback, and an anonymous function changes nothing around it, so a walk can't collect |
| `while cond` and `while let` | A second name for one mechanism, `for cond` and `for let` |
| The three-part `for init; cond; step` of C and Go | It would be the only `;` in Kova; unsigned countdowns need `i - 1` throughout the body and strides overflow near `T.MAX`. Reversed walks, about 2% of loops in Go's, Rust's and Zig's standard libraries, get `.reversed()` |
| A range with a step, `.step_by(k)` or `0..<n by 4` | Which end is included gets confusing counting down; with `chunks(n)` and `for cond`, what is left is about 0.4% of loops in Rust's standard library |
| `.rev()` or `.reverse()` for reverse iteration | Kova doesn't abbreviate walk names, and `.reverse()` is one token from the in-place `->reverse()` |
| The value first, `for x, i in xs`, as Zig, Odin and JavaScript's `forEach` | Most languages, and every agent writing blind, put the position first |
| `for k, v in m`, or a bare `for` over a map giving its keys (Go, Python) or values (PHP) | The order of two names, or which part one name gives, is habit, so a swap compiles silently where keys and values have one type; `e.key` and `e.value` say which is which |
| `m.keys()` beside `m.entries()` | `e.key` gives it, and a key with `m.at(key)` is a second lookup per entry |
| Automatic tail-call optimisation | Cleanup after the last call makes tail position invisible; adding a local would silently bring back stack growth; development and release builds would have to agree |
| A semicolon after every statement | A token on each of about 1,777 dry-run statements, where none broke an expression outside brackets. `x` and `x;` at the end of a block would mean different things, as in Rust |
| Optional semicolons, as in JavaScript and Kotlin | Two spellings of every statement |
| A line that starts with any binary operator continues the one before, as in Swift | A line that starts with `-x` or `(` could be a new statement |
| An `if` or `match` that gives a value, and a block that gives its last line, as in Rust | A value with no keyword on it, in the same braces where `return` means something else, so a reader has to know which blocks give values; adding work to an arm forces the whole construct into another form |
| A ternary, `c ? a : b` | Ten values in the dry run's 2,543 lines depend on a condition. `?` and `:` already mean an optional type and a field's type, and nested ternaries need a rule of their own |
| `let mut x = v`, as in Rust | `mut` is Kova's one mark for opening storage another name owns for writing; on every changing local it would more than double, and `let mut x = y` would sit close to a writable view, `let x: mut T = mut y`. Rust's habit reads `mut` beside a name as a changeable copy |
| No keyword on a local, Go's and Odin's `x := v` and `x: T = v` | The left edge no longer says which lines declare: a declaration, an assignment and a call each start with a name, and `x: T := v` stacks `:` and `:=`. Reviews that rewrote functions from the cases this way ranked it below every form with a keyword |
| `const` for a local that never changes, as in JavaScript | A `const` is worked out at compile time ([Modules](modules.md)); a local runs when its line is reached |
| `switch` and `case` | In every language with a statement `switch` (C, Java, TypeScript, Go, Swift, C#), `break` inside it leaves the switch; here it leaves the loop, so a habit would be wrong with no error. `case` repeats a keyword on every arm |
| `A \| B` for grouped patterns | Alternatives are a list, and a list is separated by commas |
| Destructuring patterns, Rust's `Enum::V { a, b: x }`, with `..` rest and `match mut` | Most bound fields repeat `name: name`, and binding needs its own rules for views, moves and grouped arms; variant narrowing reuses the narrowing optionals have. A rest form lets every `match` ignore a new field without a word |
| `_` covering `null`, as Rust's `_` covers `None` | `match r.error { E.A => …, _ => fail() }` would silently send success to `fail()` |
| Overlapping patterns, the first match running, as in Rust | Likely a mistake, and the order of explicit patterns would carry meaning |
| A guard on an arm, `n if n > 5 => …` | A second place to branch, and an arm that looks as if it covers a value but may not |
| A range with one bound in a pattern, `5.. =>` | A second spelling of a range; `T.MAX` as a bound does the job |
| Omitting defaulted fields silently, `Limits{ grace: 30s }` | Omitted fields are hidden in a diff, and a new defaulted field is filled silently at every literal |
| `..Default::default()` or `..base` struct update, as in Rust | With no update from another value, `default` would be the same word at every use; `..base` mixes partial moves and borrows of owned fields |
| Zero values for every struct, as in Go | A type whose zero is invalid, as a random generator stuck at 0, can't refuse one, and literals stop being explicit |
| Field defaults that call functions or allocate | `..` would hide calls and allocations on the line |

### Not yet

- **A line that ends in a binary operator continues, as in Go.** The next line then looks like a new statement in a diff. It accepts everything the bracket rule does, so it can be added if parentheses prove a burden.
- **A line that starts with `.` or `->` continues the one before.** Unambiguous, since no statement starts with either, but a second rule beside brackets; with no iterator values, long chains are rare. Iterator values would bring it.
- **An explicit tail call, `become f(args)`, to a function with the same signature.** The word is reserved. The guarantee must hold in both build tiers and account for pending cleanup and the call ABI; a program that needs deep tail recursion would bring it.
- **A value-selection form, a table or `yield` from a branch.** It would bring back the boundary between one-line and multi-statement arms that statement-only `match` removes; a program with many value tables would bring it.

## Open questions

110. **A `T!E` view assigned to a `let` declared without a value** (planned).

### Deferred until a program needs it

295. **An iterator as a value.** An iterator's call stands only after `in`, also for `std`'s walks. A value would give `collect`, `join`, `take` and `map` as `std` code (5 sites in 3 programs worked around them in 2–4 lines), and functions over anything walked (52% of other languages' iterator declarations are used as values, most through an interface; 0 of 6 writers asked wanted one).
     - **A: none.** + nothing new; − each adapter is a loop written out.
     - **B: passed down only.** A parameter `w: walk T` (spelling open) takes an iterator's call or a `std` form, used only after `in` in the callee, never stored, returned or bound, as a view isn't: `fn collect<T>(w: walk T) List<T>`, `let names = collect(take(r.oldest_first(), 5))`. + adapters and generic walks, nothing outlives the caller, so views stay safe and the walk is passed as its function and arguments; − a parameter kind, and a cost unmeasured: one call an item only if each call site is its own instance, as a generic is.
     - **C: a full value, Rust's.** Stored, returned, paused and resumed, `zip(a.items(), b.items())`. − a state machine with every live local hoisted and a frame stack for recursion, a stored view and a half-run iterator's owned locals to check.
     - Recommendation: B when `std` wants `join` or `collect`, after a spike measures it; C only for a program that must pull two walks in step or resume one, which positions do.
