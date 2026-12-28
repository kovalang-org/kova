# Memory

Part of the [design brief](README.md). Related: [Strings and slicing](strings.md) (string views, slicing), [Errors](errors.md) (optionals, narrowing), [Generics](generics.md) (function values), [Collections](collections.md) (`std`'s containers, lookups by key).

In one line: ownership-based value semantics. Every value has one owner; a name is its own value, or a view of a place that can't be stored. Plain data is copied, an owner moves, `.clone()` is the only written copy, and every change is marked where it happens. The [development checker](tooling.md#required-marks) writes missing marks when only one choice is possible.

## Ownership and drops

- **Every value has one owner and is dropped when the owner goes out of scope or is given a new value.** No GC, no manual `free`, no `defer`. This removes leaks and double frees as a class, along with the boilerplate.
- **Every owned value is dropped once**: at the end of its scope, when it is assigned over, and at a `return`, `break`, `continue` or `try` that leaves it. Nothing is dropped after it has moved, and `panic` drops nothing. A temporary that nothing takes is dropped at the end of its statement. The value a `match` is on lives until the `match` ends.
- **Drops run in Rust's order.** A scope's locals go last declared first. A value's own `cleanup` runs before its fields are dropped. Fields go in the order declared, and items first to last. A program sees this order only through a `cleanup` of its own, for example a connection that must close before the pool it came from.
- **A type that frees something of its own implements `std::Cleanup`, whose one function is `fn (x: mut Self)->cleanup()`** ([Effects](effects.md#cleanup)). It runs when the value is dropped. `Cleanup` names the purpose, while Rust's `Drop` names a mechanism, and a reader new to it asks "drop what?". Rust's `Drop` and `drop(x)` are errors that explain cleanup, so a writer trained on Rust learns it from the error and the reader gets the clearer name ([Principles](README.md#principles)).
- **A drop hands `cleanup` the value where it lies, never a copy.** So a `cleanup` that wipes a key, or uses an address a C library registered, sees the value's own memory.
- **A value kept only for its drop is held by a block: `hold try fs::Lock.open(path, io) { … }`.** The value has no name and is dropped on every way out of the block. Only a value whose type exists for its drop can be held: a `std::Cleanup` type with nothing readable and no function but `cleanup`, such as `fs::Lock`, or a value that holds one. Such a value is never dropped where it is made: one alone on its line, or bound to a local nobody uses, is an error whose fix is `hold try … { … }`. The one exception is a test's check that a lock is free, `testing::expect(fs::Lock.open(p, io.within(0s)).error == null)` (or `!= null`) in a test file, which lets go at once ([Effects](effects.md)): an assertion's place holds nothing the lines after it count on. Holding a `T!E` gets the fix `try`, so a forgotten `try` holds nothing. An error tested by hand is bound, tested, then held on the next line with `hold own board { … }`, after the `if` or `match`, never inside its success branch (`hold-late`, whose fix moves it): one place where a held local starts, found in one look, and no extra indent. A `spawn` inside a `hold` into a `taskgroup` outside it is an error, because the value lets go first. Why: holding something for a stretch of code is a scope, not a name. The braces show where it starts and where it lets go, as with `lock m { }` and `taskgroup (io) { }`. Rust's traps, `let _ = lock()` letting go at once and a guard whose end is implicit, are each an error here.

## Copies and moves

- **A value that owns nothing is copied, and every other value moves.** A `let b = a`, an assignment, a literal's field, an `own` argument and a `return` each copy plain data, such as a number, a handle or a struct of them, and `a` stays usable. Any other value (a `String`, a `List<u8>`, a struct holding one) is moved by each of these except the `let`, and the assignment that gives a `let` declared without a value its value, which view it ([Names for places](#names-for-places)). A move out of a place is marked `own` where it happens, `let b = own a`, except the one a `return` hands back. A copy has no word. Why: a move and a copy cost the same and never share storage, so the only difference is whether the old name stays usable. The word marks exactly that, on the line where it happens. A word on each copy would only mark that a name is read again further down: of 95 lines in the cases that wrote one, 10 came before a change to either value. Go, C and Zig copy plain data the same way.
- **Whether a type is plain data follows from its fields, with no marker.** Numbers, `bool`, function values and raw pointers `Ptr<T>` are plain data. So is a struct, an enum, a `?T`, a `[N]T` or a `T!E` made only of plain data. Two kinds of type are excluded even then: one that implements `std::Cleanup`, and a C handle, meaning a package's struct or enum that holds a raw pointer ([C ABI](c-abi.md#a-c-handle)). So `?u8`, `[4]Point` and `std::Handle<Entry>` are copied, and `[2]String` moves. Why: the fields are the fact, so a marker could only disagree with them. Adding a `String` field turns every line that copied the type into an error, which shows a reviewer each place where a free copy became a move or an allocation.
- **`x.clone()` is the one written copy, the deep copy of an owner, and it may allocate.** The compiler writes it from the fields. A C handle and a `std::Cleanup` type get none unless they write their own, and only they may declare `clone`. On concrete plain data, `.clone()` doesn't compile, and neither does `x.copy()`. No type declares `copy`. A `.clone()` on a line always means a copy that may allocate.
- **`std::Clone` is a constraint, never an interface value.** A generic body that copies a `T` needs `T: std::Clone`, and plain data satisfies it without allocating. A type that writes its own `clone` names `std::Clone` on its type line, with the condition its hook needs, as a declared `==` names `std::Equality` (planned). Copying a value with no clone is refused at compile time, even an empty `List<fs::FileReader>`. A file or socket has no meaningful copy, and the type line tells a reader which instances can be copied without finding the hook.
- **A moved name can't be used until it is given a new value** (Rust's rules). Assigning to a moved `var` makes it usable again, so a loop can build a value from its last one: `lhs = Expr.Bin{ op: op, lhs: own lhs, rhs: own rhs }`. A move in one branch, or on the right of `&&` or `||`, counts as a move after it. A move in a loop body is an error unless the pass assigns the name again or leaves the loop. Only the whole value, or a field that moved out, can be given a new value.
- **A field moves out of a local the function owns (`let p = own line.from`) or out of a new value.** The whole value is then unusable until the field gets a new value, and the rest drops as usual. Where `r.error != null` is known, a missing field of the success blocks neither `own r` nor `own r.error`. A field also moves out of an optional, `T!E` or enum local once a test or a `match` arm has narrowed it: `keep(own response.body)` after `if response.error != null { return … }`, or `own r.error.why` on the error side. The test is already written, so naming `own response` first would tell the reader nothing. Rust names the value in the test (`let Ok(r) = res else`); Go copies. No field moves out of a borrowed parameter, out of a value that isn't narrowed or isn't the function's own, or out of a value without a name that may be a view, such as an element.
- **No part moves out of a value whose type implements `std::Cleanup`, at any depth.** Its `cleanup` gets the whole value, and a value with a part gone would skip it and leave a file or a C handle open. This is Rust's rule (E0509).
- **A value behind `mut`, or an item of a list, moves out only by putting another in its place.** `mem::replace(mut slot, new)` returns the old value, and `mem::swap(mut a, mut b)` exchanges two. Both are ordinary generic `std` code. Something must stay behind, because the owner will still drop it.
- **A call can't pass one value with `own` and also an overlapping place**, such as `a` and `a.x`, in the same call. Separate fields are fine, and so is plain data, which `own` copies: `ps->push(ps[0])` compiles on a `List<Point>`.

## Borrows and parameter modes

- **References are not values: they can't be stored in a struct or returned.** That means no lifetimes to annotate and no analysis across functions. The one exception is a view returned through `in` ([Returning a view](#returning-a-view)), without which common string and slice functions couldn't be written.
- **A parameter is read-only (the default), `mut` (the caller sees the changes) or `own` (the callee takes it); the first two borrow.** The mode says what the callee may do, and the compiler picks registers or a pointer.
- **An `own` parameter behaves as the callee's `var`.** Nobody else can see the value, and each change inside the body is still marked at its call.
- **`own` on a concrete plain-data type doesn't compile**, because `n: own u32` would be a second spelling of `var m = n`. It stays legal on a type parameter. It is also legal on a function type, where it limits the argument to a declared function the body may keep ([Generics](generics.md#function-values-and-callbacks)), and on a handle C gives up to an `export c fn` ([C ABI](c-abi.md)).
- **A call marks what it may change: `f(mut pos)` for an argument, and `xs->push(4)` for the value a function is called on.** `->` is required exactly when the function is declared on a `mut` value, and doesn't compile otherwise. A reader sees which calls change state without opening the callee, and an arrow that could stand on a read-only call would tell them nothing.
- **`mut` at a call is followed by a place the caller can name, or by a call that hands one out (`mut V in m`).** So `f(mut a.b)` and `f(mut grid->row(3))` compile, and `f(mut a->b())` of a `b` that returns an owner doesn't. The place has the parameter's type exactly: a `u8` isn't wrapped for a `mut ?u8`, and a `u32` isn't widened for a `mut u64`. A change to a temporary would be lost, and wrapping a place would mean copying in and out, which is hidden work.
- **Any number of readers or exactly one writer, checked inside each function body.** This is Rust's rule, but a borrow never outlives the body that made it.
- **A call borrows its arguments only once all of them have been evaluated.** A primitive argument (a number, a `bool`, a function value, a raw pointer, or a `?T` or `[N]T` of one) has been copied by then, so `xs->push(xs.len())` compiles; other plain data is borrowed as a `String` is. A view isn't copied: `names->push(names.get(0))` doesn't compile while the view into `names` is in use.
- **Inside one call, a place borrowed with `mut` or `->` can't also be another argument where the two overlap.** Two different fields don't overlap, so `mem::swap(mut pair.first, mut pair.second)` compiles, and `f(mut a, a)` doesn't. A primitive is copied when its turn comes (`add(mut n, n)` compiles), and so is plain data an `own` parameter takes (`ps->push(ps[0])`). The argument for the parameter `in` names is borrowed even when primitive, since the view the call returns lies in it.
- **A later argument that moves or changes what an earlier one borrowed doesn't compile**, as `put(mut s, keep(own s))` and `sizes(s, grow(mut s))`: the earlier argument would read a copy taken before the change. A borrow inside a later argument that ends before the call, as `s->push(s->pop() ?? 9)`, is fine, and so is a change that leaves the borrowed place where it is (`b.items->push(b->reset())` pushes onto the new list). The same holds for comparisons, indexes and slices: `s == grow(mut s)` and `p != p->shifted()` don't compile, as which `p` is read is the reader's puzzle, and the fix spells it out on two lines. An arithmetic operator takes plain data and copies its left operand before the right one runs, so `v * v->bump()` compiles and multiplies the old `v`.
- **One word, *borrow*, names what a call, a view or a task does to a value it reads or changes in place.** The taker is always the subject: "the task borrows `xs` with `mut` until the `}`". A borrow ends at the call's return, at the view's last read, or at a `taskgroup`'s `}`. "Borrow" is never a parameter mode, and no other word (lend, loan) names the relation. It is the word a writer knows from Rust, and one subject gives every sentence one point of view.
- **A call borrows the parts of a literal it is given directly for a read-only parameter, as it would borrow a name.** The same holds for a literal it is called on with `.`. So `process::Command.new("sh", ["-c", script])` compiles with `script` a read-only parameter, as does `Pair{ a: "-c", b: script }.total()`. Each part holds its place until the call ends. Other literals own and move their parts: one bound with `var`, given with `own` or `mut`, or given to a task, and an array literal bound with `let` or compared with `==`. A struct literal bound with `let` or compared may be a view instead ([Returning a view](#returning-a-view)). A read-only `for x in [a, b]` borrows the parts until the loop ends. A literal of a `std::Cleanup` type, or of a type with an `indirect` field, keeps owning its parts, so its `cleanup` runs once. Why: the callee only reads, and the literal ends with the statement. A move would give away a value nobody keeps, and a `.clone()` would copy what the callee copies again. Go copies the strings' headers, so its literals never ask.

## Returning a view

- **A function that returns a view writes `in` and one read-only or `mut` parameter after the return type: `fn (s: String).trim() String in s`.** With no `in`, the result is an owner. A caller learns which it gets from the signature, never from the body. The parameter need not be the first: a struct can't hold a borrow, so a lexer takes its source as a separate parameter and returns tokens inside it.
- **The result can be of any type**, such as an element of a list or a field of a struct. In `T!E` only the value is a view, and the error is an owner. A returned view is read-only unless the result's type is `mut V in m` ([Names for places](#names-for-places)).
- **The named argument stays borrowed until the view's last read on any path**, checked inside the caller's body like any borrow.
- **A view is never stored, moved or dropped.** It is bound with `let`, read, compared, indexed, sliced, passed to a read-only parameter, or returned through `in`. Anything else is an error whose fix is `.clone()`. So a loop can't narrow a view with `rest = rest[1..]`; it walks by index.
- **A local may be a view on one path and an owner on another.** `let ys: List<u32>` can get `items_view(xs)` in one branch and `List<u32>.from([8, 9])` in the other. Reads are the same either way. The owned list is dropped only on the paths that made it, and `xs` counts as borrowed until `ys`'s last read. Why: "use the caller's value or build a default" is a common shape, and forbidding it would cost a `.clone()` on the view branch. Rust needs `Cow` for it.
- **Only a call marked `in`, a slice, `trim`, a struct literal of views, a `??` on a view and a `let` of a place make a view.** A view of a literal is still a view. A view of a value nothing names can't be bound, because the value is dropped at the end of its statement. The value a loop's header makes is dropped as the loop ends, so the body may bind views of its items, and a task whose group ends inside the pass may read them. A primitive a call marked `in` gives is not such a value: it is read where it lies until it is copied, so `let rest = m.at(k)[1..]` is a view of `m`, a loop over `m.at(k)` reads `m`, and `m` can't change while either is in use.
- **A struct literal that holds a view is itself a view** of every value its views lie in, and it is returned through `in p` when they all lie in `p`. `s.cut(sep)` returns one: `std::Cut{ before: s[..<at], after: s[at + sep.len()..] }` ([Strings](strings.md)). Its fields are numbers, `bool`s, `String`s, optionals of them, and structs or enums made of those. A place reached through a name that views ([Names for places](#names-for-places)) is a view in it, since nothing can be moved out of such a name: `let d = Pair{ a: p, b: g.kids[0].name }` with `p` and `g` parameters. A name that owns gives its value away only after `own`, and a `mut` name may change what a view would show, so neither gives a view. That holds where the literal is bound with `let`, returned through `in` or only read, by a call or an operator: one that is stored or given away needs an owner in each field, and the error stands at the field. An owner beside a view in such a literal is an error, because nothing would drop it. Why: otherwise no function could return two parts of one value, and a tuple would be a second kind of type doing a struct's job, with positions where a struct has names.
- **`a ?? b` where `a` is a view is a view of what either side lies in** (provisional): `hit.optional("port") ?? "0"`, `find(line) ?? fallback`. A parameter, a loop's item or a part of one on the left is a view as well, where the value is only read, bound with `let` or returned through `in`: `q ?? "none"`. Nothing moves, and both sides stay borrowed until the value's last read, as a struct literal of views holds every value its views lie in. `b` is a view, a literal or a place. A new value there, `find(line) ?? "x".clone()`, is an error whose fix names it first with `let`; `own` on either side is an error whose fix removes it. Returned through `in p`, each side lies in `p` or is a literal, so `?? other_param` is an error whose fix returns an owner. Where an owner is wanted, the copy is of the whole value, `(find(line) ?? "0").clone()`. An owner on the left still moves, and a view on the right of one is an error. Why: a default for something absent is the commonest use of `??` on a view (an absent regex group, a header that isn't there). A move would need a `.clone()` of the view first, and Rust's `opt.unwrap_or("0")` gives a `&str` that borrows both sides the same way. A new value on the right would be dropped only on the path that made it, which a `let` declared without a value does with a drop flag; as an argument it could live to the end of its statement. Refusing it is the easier choice to reverse.
- **The body returns only what lies in the named parameter**: a part of it, a view another call returned from it, or a literal. An iterator marked `in c` yields views the same way, and one without `in` yields owners ([Control flow](control-flow.md)).
- **Binding a view of plain data copies it, so the borrow ends at once.** After `let h = index.get(key)`, `index` is free to change.
- **`in` is the loop keyword in a second position.** Nothing else can follow a return type, so the two can't be confused.

```rust
fn (s: String).trim() String in s { … }
fn (xs: []T).get(i: usize) ?T in xs { … }
fn (lx: mut Lexer)->next(src: String) String in src { … }  // a token inside src, not inside lx

let name = names.get(0)  // a ?String inside names
if name == null {
    return
}
names->push("z")  // compile error: names is borrowed while name is in use
total += name.len()

let n = counts.get(0)  // a ?u32: copied, so counts is free again
if n == null {
    return
}
counts->push(n + 1)
```

## Names for places

A name owns its value or views a place something else owns, and either can change it or can't:

| | can't change it | can change it |
|---|---|---|
| **owns** its value | `let x = …` | `var x = …`, an `own` parameter |
| **views** a place | a parameter, `for x in xs`, `let x = xs[i]` | the same with `mut`: `x: mut T`, `for x in mut xs`, `let x: mut T = mut xs[i]` |

What a line does to a place it is given uses the parameter's three words, in three positions:

| | a parameter | an argument | a `let` |
|---|---|---|---|
| reads it | `x: T` | `f(x)` | `let a = s` |
| changes it | `x: mut T` | `f(mut x)` | `let a = mut s` |
| takes it | `x: own T` | `f(own x)` | `let a = own s` |

```rust
let cmd = args[1]                  // a read-only view of the item: nothing copied, nothing moved
let name = cfg.name                // the same of a field, whoever owns cfg
var next = own cur.next            // the field is taken: cur.next can't be used until it is given a value
names->push(own user.name)         // given away, on the line that names it
try (own draft).finish(io)         // a function called on the value it takes
let slot = mut m.slots[i]          // a writable view
slot.generation = g                // a field through it
slot.* = Slot{ generation: g, next: n }                // the whole value through it

for px in mut pixels {             // each item a writable view
    px.* = 255 - px
}

#also_mut                                              // ->at hands out a place, mut V in m
fn (m: TreeMap<K, V>).at(key: K) V in m { … }          // panics where there is no entry
#also_mut                                              // ->get: ?mut V in m
fn (m: TreeMap<K, V>).get(key: K) ?V in m { … }        // or null

tree->at(key).count += 1
totals->at(word).* += 1
let row = mut grid->row(3)
```

- **`let`, `var` and `mut` are three separate words.** `let` binds a name once. `var` is the function's own storage, which can change. `mut` opens storage another name owns for writing. A `let` can view a place (`let a = s`, or the writable `let a = mut s`), and a `var` can't. Without `mut`, a `let`'s value is deeply immutable while the name is in use.
- **`let x = place` names the place and moves nothing.** Plain data is copied. Anything else becomes a read-only view, which keeps what it lies in borrowed until its last read, with any index checked once at the `let`. So `let cmd = args[1]` and `let n = p.name` compile on any list and any struct. A `let` declared without a value names the place it is assigned the same way, on each path ([Control flow](control-flow.md#a-value-that-depends-on-a-branch)). A field of a new value is taken with no word, and an item of a constant can be viewed, because a constant lives for the whole program. Go's `cmd := args[1]` is the model: the path is written once, and the line has one meaning.
- **A place is taken only where `own` stands before it**: `names->push(own user.name)`, `cur = own next`, `own x ?? own d`. A function called on the value it takes gets that value in parentheses, `(own draft).finish(io)`, as its declaration has it. In a generic body, an unconstrained `T` always takes the word.
- **No `own` where no name ends**: on plain data, on a new value (`push(make())`, a literal, `.clone()`), or on the place a `return` hands back. `own` written there is an error, so the word never stands where nothing is given up. A view is never given away: `keep(n)` after `let n = local.name` is an error whose fix is `own local.name` or `n.clone()`. Why: a reader sees which name stops being usable without opening the callee or the type. Nine cold readers saw code without the word. They were right about `names->push(n)` 3 times in 9 and about `var t = s` 0 times in 9, each reading by their own language's habits. Three readers who saw the word were right every time. Across the cases and `std`, 1.25 lines in 100 carry it.
- **`let x: mut T = mut place` is a writable view** of a place the function may change. The name is changed through and read, but never moved out of. While it is in use, its place, and anything that overlaps it, can be neither changed nor read. So views of `m.x` and `m.y` can sit side by side, but two names into one list can't. The type carries `mut` in a parameter's spelling: `mut Slot` (a place), `?mut u64` (maybe no place), `mut ?String` (a place holding an optional). The type may be left out, in which case the check writes it. Rust's `let mut` is an error that offers both `let … = mut` and `var`. Why: a path repeated on four lines takes a wrong index on one of them and still compiles, and a `Map` hashes the key again on every line. Go's `p := &players[i]` and Rust's `let p = &mut players[i]` are among their commonest lines.
- **A function hands out a place by writing `mut V in m` as its result, where `m` is a `mut` parameter.** The caller changes it where it stands (`tree->at(key).count += 1`) or binds it (`let row = mut grid->row(3)`). `?mut V in m` is "maybe no place": where its test finds null, the view holds nothing, so get-or-insert takes one lookup (Rust's checker refuses this). In `mut V!E in m`, only the value is the place, and the caller writes `try` where it changes or names it. `mut []T in m`, `?mut V!E` and `?mut ?V` don't compile. `#also_mut` on a read-only function that returns a view declares its `->` twin, so a container writes `get` once. Why: a program's container changes an item in place as `std`'s do with `xs[i].f = v`. A callback such as `update(k, fn(mut V))` can't `try` or `break`. Compare Rust's `get_mut`, Swift's `_modify`, and Go's and C's returned pointer.
- **The whole value behind a writable view is written `x.* = v`.** This applies to a `mut` parameter, a loop's item, a `lock mut` block's data, a writable `let` and a writable result. Its fields, items and `->` calls take no mark. A bare `x = v` on a view is an error whose fix adds `.*`, so a bare name to the left of `=` is always the function's own. A read takes no dereference. Why: `px += 1` in a loop, or `n += 1` on a `mut` parameter, reads as a change to a local. C, Go and Rust write `*px`, and Zig writes `px.*`. A postfix mark reads left to right, can follow a call, and needs no rule for `*a.b`.
- **A loop's `mut` stands before the list, `for x in mut xs`, as `mut` stands before every borrowed place.** `for mut x in xs`, Rust's changeable copy, is an error. Nine cold readers read every writable form correctly.

## Arrays and slices

- **`[N]T` is a fixed array: `N` items held in place**, `N` an integer literal or a constant. It is plain data when `T` is, so `[4]u8` copies and `[2]String` moves; it has C's layout. Its literal is `[a, b, c]`, and `[256]u8.filled(0)` repeats a value. A length that isn't a constant doesn't compile (`array-length`): that is a `List`.
- **The items of a literal take their type from where it goes, as a number does**, else from the first item whose own value gives one, `[u8(1), 2, 3]`. Float literals alone make a `[_]f64`; integer literals alone with nothing to type them don't compile (`untyped-literal`): `let xs: [_]u32 = [5, 1, 4]`. An item goes in as a field's value does: an owner moves in, a view doesn't compile.
- **An array reads as a list does, with no functions of its own:** it is called on, sliced and looped over as the slice of all its items. `xs[i]` reads and assigns in place; a move out of an item doesn't compile. A slice, an array and a list have the reading functions of [The standard library](collections.md#the-standard-library), with no `first()` or `last()`.
- **`[]T` is a slice: a view of a run of items** in an array, a `List<T>` or another slice, with `mut []T` to change writable items in place. A `String` or a [`ptr::Mmap`](#raw-pointers) also lends a read-only `[]u8`. Like any view it can be a parameter, a `let` local or an `in` result, never a field, a `var`, a type argument or a result without `in`. A slice in scope views the same items to its end, so `xs = ys` doesn't compile. Rust's `&[u8]`, Zig's `[]const u8` and C#'s `Span<u8>` get the fix `[]u8`.
- **A whole array or list is accepted wherever a `[]T` is expected**, borrowed: an argument, `fill(mut pixels)`, a `let` with the type written, a result marked `in`, a `?[]T`. One rule with no exception for calls. `xs[..]` doesn't compile (`whole-slice`): `xs` is all of it. Why: Go writes `arr[:]` each time, and here the commonest call, with a list, would carry it.
- **`own []T` takes the items of an array or list the caller owns**, as `own T` takes one value: `[]T` reads, `mut []T` changes in place, `own []T` takes. It is how `List<T>.from` and `xs->append` take an array of any length. The storage stays the caller's; the callee owns the items and drops those it doesn't pass on. The items may lie in storage nothing may write, so a body passes them on whole: it doesn't change an item, borrow one with `mut`, or bind the items to a `let` (`own-items`). As with `own T`, a concrete plain-data `T` takes no `own` (`own-plain`: borrow and `.clone()`), and a view of owners passed in needs `.clone()`. A borrowed list, array or slice of plain data supplies a copy of its items.
- **`.clone()` of a `[]T` gives a `List<T>`**, as `.clone()` of a string view gives a `String`: the owner of a run whose length is known only at run time, as Rust's `to_vec`. `.clone()` of a `[N]T` gives a `[N]T`.
- **A slice can't view slices or interface values, and an array holds no view**: `[][]u8`, `[]std::Format` and `[2][]u8` don't compile, as no list or array holds either to view. An empty literal `[]` with nothing to type it doesn't compile. A constant index past an array's end doesn't compile. (Questions below.)
- **A slice of numbers has `xs.sum()`, a slice of ordered items `xs.min()` and `xs.max()`**, the slice's own functions, so a list and an array have them; `min` and `max` give null for an empty slice, `sum` gives 0. Why on the slice and not free in `math`: Go's `slices.Max` is free because Go can't attach a function to a built-in slice; `min` and `max` need only `std::Order`, so `String`s have them, which isn't arithmetic.
  - `max` gives the last of equal items and `min` the first, as `math::max` and `math::min` do on a tie, and a NaN is passed on as theirs is.
  - **An integer sum panics exactly when the total doesn't fit in `T`**, whatever the order of the items: `[i64.MAX, 1, -1]` sums to `i64.MAX`. A loop's check depends on the order, which the reader of `deltas.sum()` can't see.
  - **A float sum adds in one fixed order, the same on every machine and in every build:** 8 partial sums, item `i` into partial `i % 8`, joined by halving, the tree of a SIMD vector's `v.sum()`. The order lets C vectorise it, 7–8× the left-to-right loop, and the error grows more slowly; it differs from that loop in the last bits.
- **`==` on two slices, or a slice, a list or an array on either side, compares the items in order** when `T` has `std::Equality`. An array has `==` wherever its items do, and hashes as its items in order wherever they hash, so a digest, `[32]u8`, keys a map. A list and a slice have no hash. Go has no `==` on slices because a Go slice shares its array; a view here is no owner, and a `String` view already compares bytes.
- **`xs[i]` names an element that exists, to read or to change**, on an array, a slice and a `List`: a position in a run. A key or a handle is never in brackets: a `Map` and a `std::HandleMap` name theirs, `m.at(k)`. An index out of range panics; where absence is expected, `get` returns an optional. Only `push`, `add` and `put` insert. A user type can't define `[]` ([Alternatives considered](#alternatives-considered)).
- **An item of a list is read in place, and stays there.** `xs[i]` is read, compared, passed and called on as the item itself, and `xs[i] = x`, `xs[i] += 1`, `mut xs[i]`, `xs[i]->push(x)` change it. A move out, `let s = own xs[0]`, doesn't compile: `.clone()`, `pop` or `mem::replace`. Two items of one list are one place to the checker, so they are never borrowed apart, and a null test of `xs[i]` narrows nothing.
- **In `xs[i] = x` the index is worked out first, then the value, and only then is the index checked**, against the length the list has then: the check sees the list the write lands in even when working out `x` pushed or popped. In `xs[i] += x` the index is worked out once.
- **`xs[a..<b] = src` copies the items of `src` over the run, for plain data.** The left keeps its length; `xs[..] = src` is every item. `src` is any `[]T` of the same `T`, read and never consumed, and may lie in the same list. The lengths must be equal: a mismatch of constants doesn't compile (`run-length`), otherwise it panics before anything is written. It doesn't compile for a `T` that owns or a generic `T`, nor as a compound assignment, `xs[0..<2] += 1`: those are a loop. One item as a run is `xs[i] = y`. Why: one line shows the run that changes, where the loop is three; a form, not a function, can take plain data alone, as no constraint says plain data; five programs in the cases wrote the loop, and four cold readers (Go, Rust, Python/TS, C) read `buf[2..<6] = src` as a copy of 4 bytes.

## Recursive types and `indirect`

- **Recursive types use `indirect` fields.** It goes before a struct's or variant's field whose type is a struct or an enum, and the field holds its value on the heap. Reading or binding the field gives the value. There is no visible box type and no dereference. A type that holds itself without `indirect` doesn't compile, and the error names the field to mark.
- **A type with an `indirect` field anywhere in it is not plain data.** It moves, and `.clone()` is its deep copy.
- **Freeing a chain of `indirect` values is a loop, never recursion.** The compiler generates the drop code ([Builds](compiler/build.md#implementation)), so a list a million elements long, or a JSON document a million levels deep, frees with no stack growth, in a program whose writer wrote no recursion.
- **An `indirect` field stays at one address**, from the literal that builds its owner until the owner is dropped or assigned over whole, or the field is moved out. Assigning, `mem::swap` and `mem::replace` move bytes into that allocation and never exchange allocations. That gives the word its second job: a value whose address something keeps, such as a C struct the library points back into (`strm: indirect c::z_stream`, [C ABI](c-abi.md)). So `indirect` also stands before any `c::` type with a size. There is no second word: `pinned`, `std::Box` and `Pin` are errors that name `indirect`.

## Shared data and the heap

- **Shared and cyclic data uses `std::HandleMap<T>` with `std::Handle<T>`, an index plus a generation counter.** It is `std`'s one container for data that a value refers to but doesn't own, such as a syntax tree's nodes or a graph's. `m.at(h)` on a stale handle always panics. A handle from another map of the same type almost always panics too, because each map salts its generations. That check misses only after very many reuses of one slot, or on a clone, which keeps the salt. Why: graphs belong on the safe path, and misuse fails loudly instead of reading the wrong data. Safety costs about 1.3× a `List` indexed by `u32`, whether a handle map or an id store with a check pays it. So a second container could buy speed only by dropping the check, and a store without a check is about 30 lines of user code.
- **No allocator parameter: one heap per program, and a host can supply the allocation functions at start-up** (planned; [Programs with no OS](#programs-with-no-os-kept-open)). With automatic freeing, the parameter would mostly have bought arenas, and arenas reopen the lifetime problem.

## Raw pointers

- **A raw pointer is `Ptr<T>`, or `AnyPtr` for C's `void*` ([C ABI](c-abi.md)), both built in, and `*` writes no type.** `*` is multiplication, and `x.*` is the value behind a writable view. A program writes a raw pointer only at C's edge, where `?Ptr<u8>` costs nothing over `?*u8` and reads to someone who never wrote C.
- **There is no dereference operator for a read.** Any code can hold a raw pointer `Ptr<T>`, compare it and pass it to C. Reading or writing through one is `ptr::read` and `ptr::write`. Holding a pointer harms nothing; following one can.
- **A package follows a pointer with `std::ptr`'s functions, and `ptr::` is the mark of the line**, as `c::` is of a C call ([C ABI](c-abi.md)). There is no `unsafe` block, and `unsafe { }` is an error whose fix removes it. A reviewer searches for `c::`, `ptr::` and `Ptr<` in a signature. `ptr` is a reserved module name, so the mark can't be renamed. Why: the mark sits on the call, where a diff shows it, while a block's `unsafe` is far from a call added inside the block. A block would stand on every such line and say nothing more, it pulls checked lines in with it, and it has no value to hand out. Go's mark is the package name (`unsafe.Add`). Rust's is the block, and Rust added lints because a block hides which operation is meant. In the dry run, readers found every unchecked line by its `ptr::`.
- **`ptr::read` and `ptr::write` copy plain data with a size, and nothing else.** A type that owns would get two owners, which was the first dry run's double free. The copy ends C's promise on the line that relies on it. `ptr::read(p).field` reads only that field, because a record C hands back may be shorter than its struct.
- **`ptr::copy(dst, src)` copies a run of items between C's memory and a slice of the program's, either way**: `ptr::copy(mut buf, p)` out of C's memory, `ptr::copy(p, bytes)` into it. One side is a raw pointer and the other a slice; the slice gives the count. The destination comes first, as in `buf[..] = src`, and a slice written to carries `mut`, so the line shows the direction and swapped arguments don't compile. The items are plain data with a size, as for `ptr::read`; a byte slice takes any pointer, as `ptr::read_bytes` does. A null pointer is allowed only with an empty slice, and otherwise panics. The two may overlap. `c::memcpy` or `c::memmove` given the program's own memory doesn't compile, and its fix is `ptr::copy`. Why: a mapped file or a C buffer is read into a buffer the program already holds, with no allocation and at `memcpy`'s speed, where a byte loop of `ptr::read` ran 12× slower; and a count beside the buffer, as `memcpy`'s, can run past it and write over the program's memory with nothing to stop it.
- **`ptr::Mmap` lends a checked slice, not a raw pointer.** `ptr::Mmap.open` marks the [promise that the file stays unchanged](effects.md#a-mapped-file). Only this resource supplies the address and exact file length for `(m: Mmap).bytes() []u8 in m`; no operation turns an arbitrary pointer and length into a view. The mapping moves, cannot be cloned and unmaps once on drop, with no explicit close. The read-only slice excludes page padding. Ordinary bounds and last-use rules cover subviews and task borrows, so the mapping cannot move or drop while a view is still in use.
- **The rest of `ptr` is small.** `ptr::add(p, i)` is unchecked address arithmetic. `ptr::read_string` and `ptr::read_bytes` copy C's memory and never make a view. `ptr::cast` changes a pointer's type, only on a typed `let`. `ptr::call` calls a C function pointer.
- **`ptr::of(x)` and `ptr::of(mut x)` give the address of a place for C to keep past a call**, the one way an address outlives a borrow. A buffer's address is its first item's, `ptr::of(mut out[0])`, so the line says which address it is. No pointer type means read-only.
- **Four mistakes with an address don't compile:** passing `x` or `mut x` to a raw `Ptr<T>` parameter of a Kova function, which may keep it (the fix is `ptr::of`); returning `ptr::of` of a local; taking `ptr::of` of a part that a read-only parameter holds; and taking `ptr::of` of a part of a read view held as a copy (`borrow-copy`). A view of a struct or enum made only of numbers, `bool`s, `String`s, slices, optionals of them and such structs or enums is held as a copy, as a `String` view is: `let name = names.get(2)` or `for name in names` copies the record, and only a `String` or slice in it points into the original. `ptr::of(name.id)` would give C the copy's address. The fix takes the address through a writable view, as `ptr::of(mut name.id)` in `for name in mut names`, or copies the part into a local first, so the line says which address it is. Why: the view is a snapshot, so no part of it lies in the place it views; a writable view and a local copy are the two ways to an address the line names. The copy's address would stop tracking the original and end with the name, with nothing on the line to say so.
- **A package's `Ptr<T>` is never null; one that may be null is `?Ptr<T>`.** A pointer to a type C can't read, such as `Ptr<String>`, doesn't compile.
- **`ptr::write` through a handle's pointer counts as changing the handle** ([C ABI](c-abi.md#a-c-handle)), so two tasks that borrow the handle read-only never write through it at once.
- **`unsafe` is not a word of the language, and no `ptr::` function means more in `std` than in a package.** `std`'s lowest layer (containers, the heap, threads, unchecked indexing in measured hot paths) uses functions only `std` may call, each marked `ptr::` on its line. A package that calls one gets an error that gives its own form. Why: every reason against the block holds in `std`, whose changes are the ones most worth reading closely. Of 323 lines in `std`'s blocks, 103 called a function the block gated, and a block turned no check off. Without this rule, `std` would be a second dialect.

## Programs with no OS: kept open

A later goal: kernels and firmware ([Goals](README.md#goals)). Nothing here is built for it. Each item keeps it reachable without a redesign.

- **Running out of memory ends the program with a panic, and nothing unwinds.** For programs with an OS this stays, as in Go, Swift and Rust's `std`. On Linux an allocation rarely fails, and an error on every allocation would put `try` on most lines for exits no test runs. The failure such a program does meet, a size taken from its input, is met where the input comes in: a `std` function that sizes an allocation from outside data takes a limit (`read_json(limit)`). There is no promise that the panic can be caught, so ending only a task or a request later breaks nothing.
- **Containers for programs with no OS: each is written once, its growth can fail, and its type fixes its heap.** Inside `std`, a `RawList<T, H>` grows with an `AllocError` and leaves the container whole. `List<T>` passes the program's heap and panics in one place. Rust for Linux has this shape (`KVec`, `VVec`). Storing the allocator in each value is rejected because it costs 8 bytes in every container (Zig 0.15 made its unmanaged `ArrayList` the default for that reason). Passing it to each call is rejected because a drop takes no argument. Constraint kept: no public `std` signature shows how memory is allocated, so `std` can split later without any program changing.
- **`std` in three layers by what it needs: core (no heap, no OS), heap, os.** A function that allocates gets a form that writes into a caller's buffer where a no-OS layer needs one (Go's `hex.Encode` beside `EncodeToString`). Constraint kept: new `std` code that needs no heap or OS calls none.
- **The language allocates with no `std` call on the line in a few places:** interpolation (and `debug_print`), a value with an `indirect` field, a `spawn`'s task record, `.clone()` of an owner, a very deep drop, `main`'s arguments, an `export c fn` that returns a handle, and `String.from` without a spare byte. A no-OS build refuses each one, or gives it a form that can fail. Constraint kept: a new feature that allocates behind the line has a form that doesn't.
- **The runtime allocates through two functions**, so a host's heap replaces two functions.
- **A plain struct's layout is unspecified, so the compiler may reorder fields to save padding.** Equality, hashing, serde and drop follow the fields, never the bytes. A `c struct` and a `c::` struct keep C's layout, as do [geometry vectors](c-abi.md#c-structs-unions-and-function-pointers); a declared layout (question 306) would let a program specify its own exact bytes.
- **Not built and not held:** volatile access, inline assembly, a no-OS target and its entry point, a panic hook, an entropy source for hash seeds, atomics (question 308), alignment control (307), a declared layout (306).

## Costs accepted

- **Allocation is not visible in signatures**, while I/O is.
- **`own` stands on 1.25 lines in 100, and no writer brings the habit.** No common language marks a move, so each `own` first shows up as an error with its fix.
- **Plain data is copied without a word, whatever its size.** `let saved = table` on a `[4096]u8` copies four kilobytes. A parameter borrows, so a call copies nothing.
- **A change to a copy is not a change to the original, and no word marks the copy.** After `var e = entries[i]`, `e.val = 5` changes `e` alone, where a reader with TypeScript or Python habits expects one shared value. A copy that is changed and never read is `unused-local`.
- **A `let` can't hold a view of plain data.** `let n = nodes.get(id)` on a large struct copies it, and a null test can't narrow an item in place.
- **A type stops being plain data when it gains an owning field**, which turns every copy of it, in every module, into an error. A library can't promise that a type stays free to copy. To be looked at again when packages exist.
- **An `own` parameter can change inside the function**, so only a read-only parameter promises an unchanged value.
- **A view comes from one parameter only.** A `max` of two arguments takes them with `own` or returns a copy.
- **`in` has two jobs:** the loop keyword and the mark of a returned view.
- **The error for a view in a struct comes where the struct is stored or returned, not at its literal.**
- **"May change" has two spellings at a call, `mut` and `->`.** `->` means a pointer in C. Types built for sharing (`Mutex`, a channel, `std::Stop`) change through `.` ([Concurrency](concurrency.md)).
- **`slot.next = n` changes `m` with no mark but the `mut` on `slot`'s line.**
- **Writable names don't cover two items of one list at once** (use indices or `->swap`), a writable name inside an anonymous function, or a loop that takes each item in order.
- **`cleanup` is called by hand in other languages** (Zig's `defer`, Go's `t.Cleanup`), so an agent with that habit meets an error first.
- **A result that isn't an error union can be dropped silently** ([Errors](errors.md#costs-accepted)), so `ascii::is_digit(c)` alone on a line does nothing, and a bare `m->add(own x)` loses the handle.
- **Dropping a very deep structure may allocate** its work stack. Running out of memory there panics.
- **A tree of `indirect` values allocates and frees each node.** On binary-trees that is as fast as C with `malloc`, 4–6× slower than an arena, and 2× Zig. The same tree in a `List` by index is 4× faster, within 15–20% of Rust's `bumpalo`.
- **Handle-based and tagged data runs about 1.25–1.5× slower than pointer-based C**, even with checks off. A handle map costs about 1.3× a `List` indexed by `u32` and 3× its bytes per node; the generation check is about 3% of that.
- **A handle given to another map of the same type isn't always caught.** A map number in every handle would catch it, at 4 bytes per handle and 15–190% more time.
- **Per-request scratch of mixed types costs what owned data costs in Rust**: about 3× `bumpalo` on small requests, level with Rust's `String` and `Vec` and with Go. Written as spans into the request, it matches `bumpalo`, at the cost of `span.of(text)` where a reference would read.
- **A copy into a run at an offset writes the length twice**, `buf[at..<at + src.len()] = src`, and a run of owners is copied by a loop.
- **Embedded targets with no heap** are limited to fixed-size pools and stack data.
- **Pointer tricks such as tagged pointers and intrusive lists aren't available to a package.** They need `std`'s lowest layer or a line of C.
- **Nothing checks how long an address stays good.** After `ptr::of`, a `push` that moves the items, a move, or the end of a scope leaves C holding a dead address. Only `ptr::of` written in a `return` is caught. The `ptr::of` line is where a reviewer starts.
- **Indexing into a C array is never checked**, since C's memory is never a view. `ptr::add` is about 3% slower than C's `p + i` under clang.
- **`ptr::of(x)` gives a pointer C can write through**, even when `x` is a `let`.
- **The address of a part of a record a lookup or a loop reads takes a writable view** (`ptr::of(mut …)`) or a local copy, when the read view is held as a copy.
- **A function that wraps a `ptr::` call shows its callers only the `*` in its signature.**
- **No single word finds every line where `std` does more than a package can.**

## Alternatives considered

| Idea | Why not |
|---|---|
| A tested local held as the first line of its `else` or `null` arm, as Rust's `match` on `try_lock` | Two places a held local may start, one a level deeper; the fix moves it after the test in one edit |
| Manual `free` with leak checks in tests, as in Zig | Checks only the paths tests run, and release builds drop the checks |
| A borrow checker with lifetimes, as in Rust | Lifetimes are needed only for stored and returned borrows, and those are removed |
| Rejecting `s->push(s->pop() ?? 9)`, as Rust rejects `v.push(v.pop().unwrap())` | A call borrows its arguments once all are evaluated, so the inner borrow ends before the outer one starts |
| Explicit allocator parameters, as in Zig | Little is left to buy once freeing is automatic, and arenas reopen lifetimes |
| An arena in `std`, or `indirect` values taken from a region freed with its root | A second way to build a tree, and values in a `List` by index already come within 15–20% of an arena. Go's experimental `arena` package was put on hold because it spread into every API that touched it |
| Raw pointers for graphs, as in C | Graphs should be on the safe path |
| A box type, as Rust's `Box<T>` | Dereferencing is hard to read. `indirect` on the field needs neither the box nor the dereference |
| `.clone()` for every copy, plain data included | Copying a handle and copying a string would look alike, so a reader would open the type to learn the cost |
| A marker for plain data on the type, as Rust's `Copy` | The fields are the fact, so a marker can only disagree with them, and a forgotten one makes free-to-copy data move. An agent with Rust habits marks every small struct |
| A copy by default and a written move, as in C++ | The expensive operation would be the silent one |
| A word on every move, as Mojo's `x^` | It would mark each `return`, new value and copy, where no name ends. `own` marks only a place that stops being usable |
| `Drop`, Rust's name for the hook; `Dispose`, `Close`, `Release`, `Deinit`, `Finalize`, `Destructor` | `Drop` names a mechanism ("drop what?"). The others name something called by hand elsewhere, a garbage collector's timing, or C++'s jargon |
| A guard as a named local held to the end of its scope, as Rust's `let _guard = lock()` | The name is never read, and `_` gets a third meaning. A forgotten `try` compiles and holds nothing, and letting go early takes a helper function |
| A held value with no block, as C#'s `using var` | Its end is implicit, and `if c { hold try X }` would let go at once |
| `own mut` parameters, or an `own` parameter that can't change unless rebound, as Rust's `mut x: T` | `mut` on a parameter means the caller sees the changes. Rebinding adds a line to most functions that take a file or a builder |
| `&x` at call sites and `inout` in signatures, as in C and Swift | `&` looks like taking an address. One word, `mut`, covers one concept |
| No mark on the value a function is called on, as in Rust, Swift and V | A line with no mark would prove nothing, and the commonest change would be the unmarked one |
| A mark on the function name, as Ruby's `push!` | `!` already means "or an error" in `T!E` |
| `&T` for a returned view, as in Rust | It looks like taking an address, and suggests a reference type that fields and locals could hold |
| Working out from the body whether a function returns a view | A body is checked against signatures alone |
| A tuple of views | A second kind of type for a struct's job, with positions where a struct has names |
| A view into one of several parameters, `T in a, b`, as Rust's `longest<'a>` | A returned view almost always lies in the one value a function reads. A choice between two inputs can return which one it chose. Adding it later breaks nothing |
| `[]` defined by a user type, as Rust's `Index` | An operator that runs code the reader has to go and find. `mut V in m` does the job |
| Safe writable views spelled `*T` and `&x`, as in Zig and Go | It promises storable pointers, reads as C's `T*`, and breaks down on reads, `->` calls, `for`, `match` and `lock` |
| Writing the whole value through a view with no mark, as C++ and C# references do | `px = 255 - px` reads as a change to a local |
| Indexing in place of writable names | There is no index for a narrowed field or a `Map`'s value. On `u8`, an index loop not inlined ran 13–26× slower, because a byte store may alias the list's length |
| A storable view of a literal, as Rust's `&'static str`; extending a temporary's life to its view's, as Rust's `let r = &f()` | The stricter side, and the easier one to loosen |
| An `unsafe { }` block, as in Rust, in a package or only in `std` | `ptr::` already marks the line. The block took three lines and a `var` for one read, pulled whole checked loops in, and turned no check off |
| C's memory as a view, as Rust's `slice::from_raw_parts` and `CStr::from_ptr` | A view's promise outlives its line: `sqlite3_errmsg`'s buffer is still read after the next call reuses it. If it comes, it will be a function whose signature says `[]T in holder` |
| `*T` for a raw pointer, as in C, Zig and Rust | A sigil for a type written only at C's edge, unread by anyone who never wrote C; `Ptr<T>` reads as a type and leaves `*` to multiplication and `.*` |
| A prefix dereference, `*px += 1`, as in C, Rust and Go | `*a.b` needs a precedence rule and `(*a).b` its parentheses; `.*` reads left to right. It writes a whole value only, fields are reached through `.`, so it is rare and its familiarity buys little |
| `ptr::of` of a part of a read view held as a copy giving the copy's address | C keeps an address that stops tracking the original and ends with the name, with nothing on the line to say so |
| A read view held as a copy that also carries the address it was read from, so `ptr::of` of a part of it is the original's | Every such view, in every call and loop, carries a second word, and a view built from a literal has no place to give |
| A pointer type that can't be written through, as Zig's `*const T` | C casts it away, and `const` would then be written on every C pointer a program holds |
| `copy_from_slice`, as Rust | No constraint says plain data, so it would clone owners with no `.clone()` on the line; a method borrows `dst` with `mut`, so `src` couldn't lie in the same list |
| Go's `copy(dst, src)`, copying as many as the shorter holds | A short copy passes silently |
| A count in `ptr::copy`, as Rust's `ptr::copy(src, dst, count)` and C's `memcpy` | A count can disagree with the buffer, and past its end it writes over the program's memory. The slice already knows its length. Rust's order, source first, is the reverse of C's and of `buf[..] = src` |
| `ptr::copy_to(p, mut buf)` and `ptr::copy_from(p, src)`, Rust's pointer methods as functions | Rust's names read right only as a method on `p`: as a function, `copy_from(p, src)` reads as a copy out of `p` |
| `ptr::read(p, mut buf)` and `ptr::write(p, items)` beside the forms for one item | One name with two signatures, and `ptr::write(p, data)` wouldn't say whether it writes one item or `data.len()`, the count a reviewer checks against C's buffer |
| Slice assignment that resizes a list, as Python's `xs[1:2] = [a, b]` | A second way to add and remove items; `append`, `keep_first` and `drop_first` say which |
| `xs[i] = x` working out `x` before `i`, as Rust | Every other expression, `+=` and the page itself read left to right. Only the check of `i` has to wait for `x`, which may change the length |
| `sum` and `max` as free functions, Go's `slices.Max` | Go can't attach a function to a built-in slice; here a slice's functions are its own, and `math::max(a, b)` has the name |

### Not yet

- **Views in structs**: a struct type that holds a view and is itself a view. Six programs written without it paid one extra argument per call (`src, pos`). The cost is a third kind of value and an iterator as a value. Would bring it: a program that passes the wrong source beside a cursor, an iterator stored as a value (question 295), or http's request rule ([HTTP](http.md)).
- **A `var` that holds views**, so a loop can narrow `rest = rest[1..]` as Go's `s = s[1:]` does. Every assignment to it would need a check. Would bring it: programs that walk strings that way.
- **A moved name that is dead for the rest of the function.** It is one sentence simpler, but a loop that rebuilds a value would need `mem::replace` with a placeholder. Would bring it: cases that never refill a moved name.
- **A must-use mark that any program can write, as Rust's `#[must_use]`.** Only `std` uses one, on a few functions. Would bring it: a program that drops such a result by mistake.
- **A copy without a word that freezes both values** while either is still read. It would put a word exactly where two values come apart, but no language has it. Would bring it: writes lost to a copy in programs agents write.
- **A run of owners assigned, `xs[a..<b] = ys.clone()`.** Copies into a range are of bytes in most programs; when a program needs one.
- **Moving one item out of an `own []T`, `let x = own items[0]`, and a function type taking `own []T`.** When a program needs it; meanwhile `.clone()`, or `List<T>.from(items)` and `pop`.
- **`product`, `dot`, `mean`, and the greatest by a key, `xs.max_by(less)`.** Go's and Rust's slices lack the first three; the last waits for the decision on a slice's other functions.

## Open questions

### Question 340: the most bytes a value may take (built as A, provisional)

A type's size is the sum of its fields' sizes, so a plain tree 47 levels deep, or a long array, asks for more bytes than any machine has. Past 2^64 bytes, the compiler can't even count it. C refuses past 2^60 (clang) or 2^63 (gcc). `type-too-big` reports the first type that is too big, once.
```kova
struct Big {
    items: [4611686018427387904]u64,   // 2^65 bytes   A, B, C, D: type-too-big
}
struct Fits {
    bytes: [1125899906842623]u8,       // 2^50 − 1     A, C: fits   B, D: type-too-big
}
```
- **A: under 2^50 bytes (1 PiB)** (recommended). This is Go's limit on a 64-bit target.
  + past any machine's memory, so no runnable program is refused; far below C's, so no sum overflows
  − a type of 1 TiB, too big for any real machine, still compiles
- **B: under 2^47 bytes (128 TiB)**. This is x86-64 Linux's address space for a program with 4-level paging.
  + refuses what can't be mapped here  − 5-level paging (2^56) and other targets differ
- **C: under 2^60 bytes**. This is clang's limit.
  + refuses only what C refuses  − one C compiler's number; gcc's differs
- **D: under 2^31 bytes (2 GiB) on every target**. This is what [Core](compiler/core.md) can address in one value today.
  + one answer at the type, even for a `List` item whose native enum tag is wider than its C tag
  − rejects working programs, even one that only passes a `?Ptr<c::struct_big>` to a C struct with a 2 GiB array

Why A: naming a type need not allocate it. Report a target limit where code needs a value it cannot address. On `browser-wasm` all options require less than 2^31 bytes, so the size fits an `isize`.
Confidence: high on having a limit, medium on the number (B would be safe).
Easiest to reverse: any of them.

### Question 344: May an array hold views?

A local may hold a view and a field may not; an array holds none, so `[2][]u8` and a literal of views don't compile, and the fix holds owners. If an array may hold views, as a local may, a slice of slices, `[][]u8`, could exist too. The stricter side is the easiest to reverse.

### Question 345: Does `[]` stand for an empty slice of any type?

An empty literal with nothing to type its items doesn't compile, and the fix writes the type, `let xs: [0]u32 = []`. Read as an empty slice of any type, it would compile wherever a `[]T` is expected.

### Question 355: May a second name keep "maybe no place"? (built as A, provisional)

`let found = mut m->get(k)` is a `?mut V`: maybe no place. A second name of it either waits for the test or keeps the maybe form:

```kova
if found != null {
    let again = mut found       // A: a `mut V`, the place itself
}
let again: ?mut V = mut found   // B: also allowed, before any test
```

- **A: refuse until tested** (recommended) — a second name is always a `mut V`.
  + one form; the reader always sees the test before a write  − a second untested name needs the test first
- **B: allow the maybe form** — a plain alias of the maybe place.
  + aliasing without a test  − two names hold one maybe place, and each needs its own test
Why A: a write through either name needs the test anyway; A puts it once, where the name is made.
Confidence: medium; a program that passes a maybe place through several names untested would change it.
Easiest to reverse: A (allowing B later breaks no program).

### Deferred until a program needs it

103. **An optional or array `indirect`**, such as `next: indirect ?Node`. Go (a nil `*Node`) and Rust (`Option<Box<Node>>`) end a linked list or a tree's branch this way. For now the error suggests an enum with an end variant: `enum Tail { End, More { next: indirect Node } }`.
