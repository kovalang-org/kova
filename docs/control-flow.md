---
id: control-flow
title: Control Flow
section: language
summary: Blocks, if, exhaustive match with variant narrowing, the shapes of for, iterators, break and continue
aliases: [if, else, ternary, match, switch, case, pattern, for, while, while let, loop, range, reversed, chunks, break, continue, iterator, yield, generator]
section_aliases:
  loops: ["control-flow#for"]
  iterators: ["std::Iterator", "Iterator"]
---

# Control Flow

- [Blocks](#blocks): Braces delimit blocks; `if` and `match` do not produce values.
- [If](#if): Use a `bool` condition and brace each branch.
- [Match](#match): Cover all enum variants or use a fallback arm.
- [Loops](#loops): Use `for` for traversal, conditions and ranges.
- [Iterators](#iterators): Write `iterator` and `yield` for custom traversal.
- [Break and Continue](#break-and-continue): Leave or skip a loop iteration, optionally by label.

`if`, `match` and `for` are statements; no block gives a value. `match` is exhaustive and its patterns never overlap. `for` is the only loop.

## Blocks

- A bare `{ ... }` is not a statement. You don't need a scope block to end a borrow: the borrow ends after its last use on each path (`kova doc ownership#views`).
- No block gives a value: `let x = if c { 1 } else { 2 }` is `if-value`, `c ? a : b` is `ternary`.
- To choose a value, declare a typed `let` with no value and assign it once on each branch (`if`, `match`, `lock`, `hold`, `taskgroup`). Reading it on a path that didn't assign it is `unassigned`; a second assignment is `assigned-twice`; one inside a loop the `let` is outside of is `assigned-in-loop`.
- A `var` with a starting value may be rejected as `branch-let` if the branches choose its value just once. Drop a starting value that is always overwritten, or put a separate default in the final `else`. Keep `var` for a real update, such as a clamp that reads the starting value, or when the starting value must be evaluated before the branch.
- A default for an optional is `a ?? b` (`kova doc errors#optionals`).
- Bodies always have braces; headers take no parentheses (the formatter removes them). Layout: `kova doc syntax#layout`.
- `return`, `break`, `continue` and `panic(...)` stand on their own line, or as the one statement of a `match` arm.
- A function ends on every path when its last statement is a `return`, a `panic(...)`, an `if`/`else` or `match` whose every branch ends so, or a `for { }` with no `break` (`missing-return` otherwise). A line after one of these is `unreachable`.

## If

- The condition is a `bool` (`condition-type`): write `n != 0`, `x != null`.
- There is no `if let` (`if-let`). Testing an optional or an error union narrows it for the code that follows: `if x == null { return }`, then `x` is the value (`kova doc errors#optionals`).

## Match

`match` evaluates its subject once and runs one arm. No fallthrough (`fallthrough`): values that share a body share an arm, `1, 2 => …`.

- **Subjects**: an enum, an integer, a `String`, or `?T` of one of those. `bool` and floats are `match-type` (use `if`).
- **Patterns** bind and destructure nothing: an integer or character literal, a string literal without `${}`, a constant of the subject's type, a range of literals or constants (`0..=9`, `1..=i64.MAX`), a qualified variant (`Op.Add`; bare `Add` is `bare-variant`), `null`, or `_`. A plain name must be a constant (`pattern-name`). A range holds two or more values (`one-value-range`, `empty-range`). No string ranges.
- **Alternatives** are comma-separated: `Op.Add, Op.Sub => return 1`. No `|`, no guards (`arm-guard`): put the `if` inside the arm.
- **Exhaustive**: cover every value or add `_` (`incomplete-match`); a `String` match always needs `_`. Patterns never share a value (`overlapping-arms`), so arm order doesn't matter. `_` is the last arm (`wildcard-last`).
- **Optionals**: name `null` explicitly, in its own arm or as `null, _ =>`; `_` never covers `null`. Only `null` and `_` is `match-null` (use `if`). An arm without `null` narrows the subject to `T`.
- **Arm bodies**: one simple statement inline (`Pattern => stmt`), otherwise `Pattern => { ... }`; an `if`, `for` or `match` needs the braces. An empty arm is `=> {}`.
- **Variant narrowing**: an arm whose only pattern is one variant narrows the subject to it, so payload fields are read, written and moved through the subject (`t.val += by`). Assigning the subject, or borrowing it whole with `mut` or `->`, ends that (`narrowing-ended`). The subject must be a local, a parameter or a field path: bind a call's result with `let` first. A grouped arm or `_` reads no payload.

```kova
pub enum Tree {
    Leaf {
        val: i64,
    },
    Node {
        kids: List<Tree>,
    },
}

pub fn (t: mut Tree)->bump(by: i64) {
    match t {
        Tree.Leaf => t.val += by
        Tree.Node => {
            for kid in mut t.kids {
                kid->bump(by)
            }
        }
    }
}
```

```kova error[incomplete-match]
pub fn sign(n: i32) i8 {
    match n {
        i32.MIN..=-1 => return -1
        1..=i32.MAX => return 1
    }
}
```

## Loops

No `while` (`while-loop`), no three-part `for` (`loop-header`), no `:= range` (`range-loop`).

| Shape | Runs |
|---|---|
| `for { }` | Until `break` or `return`. `for true { }` is `endless-loop` |
| `for cond { }` | While `cond` holds; use it with a `var` for any step but +1 |
| `for let x = opt { }` | Evaluates `opt`, a `?T` (or `try` of a `?T!E`), each pass; binds `x: T`; stops at null |
| `for i in a..<b { }`, `a..=b` | Counts up by one; `a..b` is `bare-range` |
| `for x in xs { }`, `for i, x in xs { }` | Items of a `List`, `[N]T` or `[]T`; `i` is the `usize` index |

- **Ranges** are syntax, not values (`range-value`), with bounds evaluated once. The counter has the bounds' type, `usize` for two literals (`i32(-3)..<3` for signed), and can't be assigned (`assign-counter`). A runtime range with start past end runs zero times; `lo..=T.MAX` stops without overflow.
- **Backwards and chunks**: `(a..<b).reversed()` counts down from `b - 1`; `xs.reversed()` walks from the end; `xs.chunks(n)` gives slices of `n` items, the last shorter (`n == 0` panics). These take no index name (`loop-position`) and are not values.
- **Changing items**: `for x in mut xs` (`for mut x in xs` is `loop-mut`). Write the whole item as `x.* = v` (`write-through`); fields and `->` methods work directly. `mut` also goes before `.reversed()` and `.chunks(n)`.
- **Names**: the index comes first; `for x, i in xs` (`i`, `j`, `idx` or `index` second) is `loop-order`. `for i, _ in xs` is `index-loop` (use a range), `for _, x in xs` is `loop-position`.
- **Maps, sets and strings** name their walk (bare `for x in m` is `not-iterable`): `m.entries()`, `m.values()`, `mut m->values()`, `s.items()`, `s.bytes()`, `s.lines()`, `s.split(sep)`, `s.words()`, `utf8::code_points(s)`.
- **The source is fixed for the loop**: changing the walked value or an iterator's receiver or arguments in the body is `loop-change`. To change a list while walking it, loop over `0..<xs.len()`. Condition and `for let` headers are re-evaluated each pass, so their body may change what they read.

```kova
import std::testing

test "loop shapes" {
    var xs = List<u32>.from([1, 2, 3])
    for x in mut xs {
        x.* *= 10
    }
    var popped = List<u32>.new()
    for let top = xs->pop() {
        popped->push(top)
    }
    testing::expect(popped == List<u32>.from([30, 20, 10]))
}
```

## Iterators

There is no `std::Iterator` interface to implement. Define an `iterator` that hands each item to the loop with `yield`: `iterator (c: C).name(params) Item` or free `iterator name(params) Item`. Built-in ranges, arrays and slices can go directly after `in`; a `Map`, for example, offers `values()` for an explicit walk.

- `in c` after the item type yields views into `c`; without it, each item is an owned value.
- Called only after `in`: `for x in c.name(args)` (elsewhere `iterator-call`). `for i, x in c.name()` adds a `usize` pass count. A bare `for x in c` on your type is `not-iterable`.
- Bare `return` or the body's end finishes the walk; `return v` is `iterator-return`.
- An iterator can't fail (`iterator-error`, `iterator-try`), and `yield` can't stand inside `lock`, `hold` or `taskgroup` (`yield-place`). For a walk that fails or is stepped by hand, return `?T` or `?T!E` and loop with `for let x = try next(...)`.
- When the loop exits early, the iterator's live locals are dropped and nothing after that `yield` runs.
- `#also_mut` on a view-yielding iterator declares its writable twin, `for x in mut c->name()`.

```kova
import std::testing

pub struct Ring {
    pub slots: List<String>,
    pub head: usize,
}

pub iterator (r: Ring).oldest_first() String in r {
    for i in 0..<r.slots.len() {
        yield r.slots[(r.head + i) % r.slots.len()]
    }
}

test "oldest first" {
    let r = Ring{ slots: List<String>.from(["c", "a", "b"]), head: 1 }
    var seen = ""
    for s in r.oldest_first() {
        seen->append(s)
    }
    testing::expect(seen == "abc")
}
```

## Break and Continue

- `break` and `continue` act on the nearest `for`, also from inside a `match`. Outside a loop they are `outside-loop`; `for break { }` is `exit-value`.
- No labels: to leave nested loops, move them into a function and `return`.
