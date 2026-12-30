---
id: ownership
title: Ownership and Views
section: language
summary: Copy vs move, the let, var, mut and own modes, views and in, indirect, HandleMap, Cleanup and hold
aliases: [memory, borrow, borrowing, borrow checker, lifetime, reference, pointer, move, copy, drop, destructor, raii, gc, clone, view, own, mut, var, in, also_mut, indirect, box, recursive, graph, arena, handle, cleanup, hold, guard]
section_aliases:
  cleanup: ["std::Cleanup", "Cleanup", "defer"]
  moves: ["moved"]
---

# Ownership and Views

- [Plain Data](#plain-data): Plain data copies; owners move or are explicitly cloned.
- [Modes](#modes): A bare parameter borrows to read, `mut` borrows to write, `own` takes.
- [Moves](#moves): Use `own x` to move a named owner, but not on `return`.
- [Views](#views): Return a view with `in`; copy it with `.clone()` if you need to keep it.
- [Borrows in One Call](#borrows-in-one-call): A call cannot take conflicting borrows, even through separate arguments.
- [Recursive Data](#recursive-data): Put recursive data behind an indirect field or a collection.
- [Handle Maps](#handle-maps): Use handles for stable links to movable items.
- [Cleanup](#cleanup): Drops clean up owners; use `hold` for a resource with a block lifetime.

Every value has one owner and is dropped when the owner's scope ends or the owner is assigned a new value. No GC, no `free`, no `defer`, no lifetime annotations. A borrow never outlives the function body that makes it: references can't be stored or returned, except a view returned through `in`.

## Plain Data

Whether a type copies or moves follows from its fields. There is no `Copy` marker.

- **Plain data** copies silently: numbers, `bool`, vectors, masks, function values, raw pointers `Ptr<T>` and `AnyPtr`, and a struct, enum, `?T`, `T!E` or `[N]T` made only of plain data (`?u8`, `[4]Point`, `std::Handle<T>`), except for the owners below.
- **Owners** move: `String`, `List`, `Map`, `Set`, `std::HandleMap`, `[2]String`, any type holding one or an `indirect` field, any type implementing `std::Cleanup`, and a struct (not a `c struct`) or enum with a raw pointer or `c::` field (a C handle: `kova doc c-abi#c-types-and-handles`).

| Line | Plain data | Owner |
|---|---|---|
| `var b: T = a`, `x = a`, literal field `a`, argument for an `own` parameter | copy; `a` stays usable | needs `own a` (`own-missing`); `a` is unusable after |
| `return a` | copy | move, no word |
| `let b: T = a`; `b = a` that gives a `let b: T` declared without a value its value | copy | read-only view of `a` (see Views) |
| `a.clone()` | `copy-word`: write `a` | new owner, may allocate |

A derived `.clone()` copies each field. A `std::Cleanup` type or C handle needs its own `clone` and `std::Clone` on its type line. A field without a clone prevents a derived copy (`no-clone`). A custom clone can share resources: `http::Client` clones share a connection pool.

## Modes

A name owns its value (`let x: T = f()`, `var`, an `own` parameter) or views a place another name owns (a plain or `mut` parameter, `let x: T = place`, `for x in xs`, `for x in mut xs`). Three words mark what a line does to a place, in every position:

| | Parameter | Argument / receiver | `let` |
|---|---|---|---|
| Read it | `x: T` | `f(x)`, `x.f()` | `let a: T = place` |
| Change it | `x: mut T` | `f(mut x)`, `x->f()` | `let a: mut T = mut place` |
| Take it | `x: own T` | `f(own x)`, `(own x).f()` | `let a: T = own place` |

- `let` binds once (`assign-let`). `var` is the function's own changeable storage and can't hold a view. `let mut` is `let-mut`: write `var`.
- A `mut` parameter needs `mut` at the call (`missing-mut`). A method on `mut Self` is called with `->`. Development commands write these marks for you when the signature settles the call. They never change `let` to `var` or change a parameter. With `--release`, a missing mark is an error.
- An `own` parameter is the callee's `var`: it may change it, move it on, or let it drop. One the body never moves, assigns or borrows with `mut` warns `unused-own`.
- Through a writable view, write fields and items directly (`slot.count += 1`) and the whole value with `.*` (`slot.* = v`, `n.* += 1`). A bare `n = v` on a view is `write-through`.

```kova
import std::testing

pub fn bump(n: mut u32) {
    n.* += 1
}

test "modes" {
    var counts = List<u32>.new()
    counts->push(0)
    bump(mut counts[0])
    testing::expect(counts[0] == 1)
}
```

## Moves

- **Taking an owner out of a named place needs `own`** (`own-missing`): write `own x`, or `x.clone()` to keep `x`.
- **No `own` where no name ends:** plain data (`own-plain`), a new value such as a call, literal or `.clone()` (`own-new`), a `return` (`own-return`), an argument the callee only borrows (`own-param`).
- A method taking its receiver with `own` is called `(own d).finish()`; `own d.finish()` is `own-call`.
- **After a move** the name is `moved` until assigned again. A move in one branch of `if` or `match`, or on the right of `&&` / `||`, counts as a move after it. Moving an outside value inside a loop is `moved` unless the pass assigns it again or leaves the loop.
- **A field moves out** with `own p.left` from a local or `own` parameter, and from an optional, `T!E` or enum local once narrowed. The whole value is unusable until the field gets a new value.
- **Nothing moves out of a borrowed parameter** (`move-parameter`; a field of one, `move-field`) or a list or slice item (`move-item`). Behind `mut`, swap instead (`import std::mem`): `mem::replace(mut slot, own new_value)` returns the old value; `mem::swap(mut a, mut b)`.

In this example a development check writes `out->push(own first)`. With `--release` it reports the missing `own` instead. If you still need `first` after the call, Kova leaves the choice to you: move its last use before the call or pass `first.clone()`.

```kova error[own-missing]
pub fn names(first: own String) List<String> {
    var out = List<String>.new()
    out->push(first)
    return out
}
```

On a narrowed optional, `mem::replace(mut slot, null)` borrows the whole optional and ends the narrowing. `mem::swap` takes the narrowest type both places share: two narrowed values can swap their contents; swapping with a place that is still optional borrows both as optionals.

## Views

A view names a place without copying or moving it: `let x: T = place` of an owner, an item `xs[i]`, a slice, `s.trim()`, or the result of a call marked `in`. Reading plain data into a `let` copies it; a writable view still names the original place.

- **Many readers or one writer**, checked per function body. A view holds its source until its last read on each path; changing or moving the source before then is `borrowed`. Fix: move the change below the last read, or `.clone()`.
- A read-only view can be bound with `let`, read, compared, indexed, sliced, passed to a read-only parameter, or returned through `in`. Storing it as an owner (`push`, `own`) is `view-store`; `var` is `view-var`; returning a view of a named value as an owner is `view-return`. Use `.clone()` if the type allows it.
- A view of a temporary (`make()[0]`) can't outlive the statement (`view-temp`). Bind `make()` first, or return the owner and take the view in the caller. What a loop's header makes (`for x in make()`) lives until the loop ends, so the body may bind views of `x`; none leaves the loop.
- A view never changes what it names (`rest = rest[1..]` is `slice-assign`): walk by index.
- **Returning a view:** write `in` and one read-only or `mut` parameter after the return type. The body returns a part of that parameter (a new value is `view-lies`), also from a loop over it, with or without `mut`. The argument stays borrowed while the result is in use. In `for i, x in xs` over `[][3]u32`, `x` is a copy: return `xs[i]` instead.
- **Writable results** hand out a place: `mut V in m`, `?mut V in m`. `#also_mut` on a read-only method returning a view of its receiver also declares its `->` twin with a `mut` result: `m.get(k)` / `m->get(k)`. In an explicit function with a writable result, put `mut` on the result type, not on the `return` expression.
- A struct literal holding views is itself a view (`std::Cut` from `s.cut(sep)`). Bound with `let`, compared or returned through `in`, a place reached through a name that views (a parameter, a `let` view, a loop's item) is a view there: `let d = Pair{ a: p, b: g.kids[0].name }`. Reached through an owner or a `mut` name, it isn't: write `own` or `.clone()`. A `let` literal can borrow `String` fields but not a `List`, even inside another struct. A literal that is stored, pushed or bound with `var` needs owners in its fields. In a `T!E` result, out of a loop or in a `yield`, bind such a literal with `let` first, else it is `cannot-check`.
- `a ?? b` with a view on the left is a view of either side: `hit.optional("port") ?? "0"`, `find(line) ?? fallback`. Both stay borrowed while it is in use. A name that views is one too, where the value is read, bound with `let` or returned through `in`: `q ?? "none"` with `q` a parameter. A new value on the right doesn't compile: bind it with `let` first. A copy of it all is `(a ?? b).clone()`.

```kova
pub fn first_word(s: String) String in s {
    for i, b in s.bytes() {
        if b == ' ' {
            return s[..<i]
        }
    }
    return s
}
```

```kova
import std::testing

struct Names {
    items: List<String>,
}

#also_mut
fn (n: Names).first() String in n {
    return n.items[0]
}

fn (n: mut Names)->at(i: usize) mut String in n {
    return n.items[i]
}

test "read a name and change it through either writable view" {
    var names = Names{ items: List<String>.from(["Jo", "Bo"]) }
    testing::expect(names.first() == "Jo")
    let first: mut String = mut names->first()
    first->append(" Lee")
    let second: mut String = mut names->at(1)
    second->append(" Kim")
    testing::expect(names.first() == "Jo Lee")
    testing::expect(names.items[1] == "Bo Kim")
}
```

```kova error[borrowed]
pub fn add_and_measure(names: mut List<String>) usize {
    let first: String = names[0]
    names->push("z")
    return first.len()
}
```

## Borrows in One Call

A call borrows its arguments together, after evaluating them. `f(mut a, a)` can't borrow the same place for writing and reading (`same-value`). A later argument also can't change the place an earlier one will borrow: `f(s, grow(mut s))` is rejected when `f` borrows `s`. Compare after the change or save the old value first; `p != p->shifted()` has the same conflict.

A call can borrow the parts of a struct or array literal passed directly to a read-only parameter, without moving or cloning those parts. This also works for a literal used as a read-only receiver.

```kova
import std::testing

struct Message {
    text: String,
}

fn (m: Message).size() usize {
    return m.text.len()
}

fn total_size(xs: []String) usize {
    return xs[0].len() + xs[1].len()
}

test "read from literals without taking their parts" {
    let text: String = "one two".clone()
    testing::expect(Message{ text: text }.size() == 7)
    testing::expect(total_size([text, text]) == 14)
    testing::expect(text == "one two")
}
```

## Recursive Data

A field holding its own type needs `indirect` before the field type (`recursive-type` otherwise). The value lives on the heap; reading it needs no dereference. End a chain with an enum variant (`indirect ?Node` is not built).

```kova
pub enum Tree {
    Leaf,
    Node {
        val: u32,
        left: indirect Tree,
        right: indirect Tree,
    },
}
```

## Handle Maps

Graphs, cycles and shared nodes use `std::HandleMap<T>`, which owns the values, and `std::Handle<T>`, a plain index plus generation that copies freely.

- `m->add(own v)` gives a handle. `m.at(h)` / `m->at(h)` read or change the value; `m->remove(h)` returns it.
- A stale handle (after `remove` or `clear`): `at` and `remove` panic, `get` returns null, `contains` is false.
- Use a handle only with the map that made it: one given to another map, or to a clone of its map, isn't reliably detected.

```kova
import std
import std::testing

pub struct Node {
    pub name: String,
    pub edges: List<std::Handle<Node>>,
}

test "graph" {
    var nodes = std::HandleMap<Node>.new()
    let a: std::Handle<Node> = nodes->add(Node{ name: "a", edges: List<std::Handle<Node>>.new() })
    let b: std::Handle<Node> = nodes->add(Node{ name: "b", edges: List<std::Handle<Node>>.new() })
    nodes->at(a).edges->push(b)
    testing::expect(nodes.at(nodes.at(a).edges[0]).name == "b")
}
```

## Cleanup

Each owned value is dropped once: at the end of its scope, when assigned over, and at a `return`, `break`, `continue` or `try` that leaves its scope. A moved value isn't dropped. A panic drops nothing.

- Order: a scope's locals last-declared first; a value's own `cleanup` before its fields; fields in declaration order; list and array items first to last.
- `cleanup` receives the value where it lies, not a copy.
- A type with its own teardown implements `std::Cleanup` with `fn (x: mut Self)->cleanup()`. No field moves out of one (`move-field`; use `mem::replace`). Its `cleanup` sets fields, never the whole value (`x.* = …`, `cleanup-assign`): the old value would be dropped, which calls `cleanup` again.
- **`hold`** keeps a value only for its drop (`fs::Lock`) through a block, dropping it on every way out but a panic: `hold try fs::Lock.open(path, io) { ... }`. Binding one to a never-used local is `dropped-result`.

```kova
import std

pub struct Key implements std::Cleanup {
    bytes: [32]u8,
}

pub fn (k: mut Key)->cleanup() {
    for b in mut k.bytes {
        b.* = 0
    }
}
```

If you check a fallible guard by hand, bind its result, leave the error branch, then write `hold own guard { ... }` on the success path. A `spawn` inside a `hold` can't target a task group outside it (`spawn-in-hold`); open the group inside so its tasks finish before the guard drops.
