---
id: generics
title: Interfaces and Generics
section: language
summary: Interfaces, implements, generic types and functions, the std constraints, conditional implements, and function values
aliases: [interface, trait, protocol, impl, implements, extends, generic, generics, template, type parameter, constraint, bound, where, dyn, dispatch, polymorphism, equality, order, hash, clone, number, callback, closure, lambda, function pointer, fn]
section_aliases:
  equality: ["std::Equality", "Equality"]
  order: ["std::Order", "Order"]
  hash: ["std::Hash", "Hash"]
  constraints: ["std::Number", "Number", "std::Integer", "Integer", "std::Signed", "Signed", "std::Float", "Float"]
  generic-code: ["specialisation"]
  function-values: ["variadic"]
---

# Interfaces and Generics

- [Interfaces](#interfaces): A type says which interfaces it implements; an interface parameter borrows.
- [Generic Code](#generic-code): Generic bodies see only operations granted by their constraints.
- [Constraints](#constraints): Combine constraints with `&`.
- [Equality](#equality): `std::Equality` gives `==` and `!=`.
- [Order](#order): `std::Order` gives the ordering operators.
- [Hash](#hash): Map keys and set items need hashing and equality.
- [Function Values](#function-values): Pass a named function or write an anonymous one.

Interfaces are nominal and stated on the implementing type's own line. Generic code is compiled per type argument and may use only what its constraints grant: no specialisation, no reflection.

## Interfaces

- An `interface` lists signatures, no bodies: `fn (x: Self).f() T`, `fn (w: mut Self)->g()`, or a type-level `fn Self.make() Self`. `Self` as another parameter's type is not built: write `fn same<T: Cmp>(a: T, b: T)`.
- A type states what it implements on its definition, `struct Button implements Widget, std::Equality`, with ordinary attached functions. No `impl` blocks; another module can't add one (wrap the type).
- `interface Widget extends Named`: an implementor writes `implements Widget` and provides both sets.
- **Dynamic dispatch:** a parameter `s: Shape` or `w: mut std::Writer` borrows any implementing value through a function table. Only a read-only or `mut` parameter holds an interface value: a field, local, return type or type argument is `interface-place`; `own Shape` is not built.
- A type-level function (`fn Self.kind()`) is called on a type parameter, `T.kind()`, never through a value.
- **Static or dynamic is not a choice:** a type parameter used once, as the bare type of a read-only or `mut` parameter, is `interface-parameter`: write the interface as the parameter type. Exempt: `std::Clone`, numeric constraints, an interface with a type-level function, and `std::Error` combined with a module's interface.
- **In a hot loop,** a small method called through a function table stays a call for each item. Make it a type-level function and call it on a type parameter, as `sum_low` below: each type argument gets its own compiled copy, where the release build can inline it.
- `std::Equality`, `std::Order`, `std::Hash` and `std::Clone` are constraints only, never a parameter type.

```kova
import std::testing

pub interface Named {
    fn (x: Self).name() String
}

pub struct Button implements Named {
    pub label: String,
}

pub fn (b: Button).name() String {
    return b.label.clone()
}

pub fn title(n: Named) String {
    return "[${n.name()}]"
}

test "title" {
    testing::expect(title(Button{ label: "ok" }) == "[ok]")
}
```

```kova
import std::testing

interface Mask {
    fn Self.low(x: u64) u64
}

struct Nibble implements Mask {}

fn Nibble.low(x: u64) u64 {
    return x & 0xF
}

struct Byte implements Mask {}

fn Byte.low(x: u64) u64 {
    return x & 0xFF
}

fn sum_low<M: Mask>(xs: []u64) u64 {
    var sum: u64 = 0
    for x in xs {
        sum += M.low(x)
    }
    return sum
}

test "one loop, two masks" {
    testing::expect(sum_low<Nibble>([0x12, 0x34]) == 6)
    testing::expect(sum_low<Byte>([0x12, 0x34]) == 0x46)
}
```

```kova error[interface-parameter]
pub interface Shape {
    fn (s: Self).area() f64
}

pub fn area_of<T: Shape>(s: T) f64 {
    return s.area()
}
```

## Generic Code

- Type parameters follow the declared name, bounds joined by `&`: `struct Stack<T>`, `fn biggest<T: std::Order>(a: own T, b: own T) T`, `fn Stack<T>.new()`, `fn (s: mut Stack<T>)->push(x: own T)`.
- An attached function inherits the type's constraints and may add some on the receiver: `fn (s: Stack<T: std::Order>).largest()`. Naming an instance, `fn (p: Pair<u32, B>).f()`, is `specialisation`: write a plain function.
- **Type arguments** are always written on a generic type (`type-arguments`): `List<u32>.new()`. A call writes none when its arguments determine them (`type-argument-call`), and all of them when some type parameter appears in no parameter: `zero<u32>()`, `json::deserialize<Order>(own text)`. They are never inferred from a `let` type (`inferred-type-arguments`).
- A body uses only what the constraints grant, plus move and drop: `==` on an unconstrained `T` is `type-parameter`.
- **A `T` always moves**, whatever type it is given: take it and give it with `own`. There is no `Copy` bound (`plain-constraint`); write `T: std::Clone` and `x.clone()`, which copies plain data without allocating. A `T` under a numeric constraint copies.

```kova
import std
import std::testing

pub struct Stack<T> {
    items: List<T>,
}

pub fn (s: mut Stack<T>)->push(x: own T) {
    s.items->push(own x)
}

pub fn (s: Stack<T: std::Equality>).contains(x: T) bool {
    for y in s.items {
        if y == x {
            return true
        }
    }
    return false
}

test "stack" {
    var s = Stack<String>{ items: List<String>.new() }
    s->push("a")
    testing::expect(s.contains("a"))
}
```

A call fixes each type parameter from the first argument whose parameter type contains it. Later arguments must fit that type; number literals and `null` are considered after arguments with types. A callback argument's written parameter and result types can fix type parameters too.

Recursive types and calls can't grow their own type arguments indefinitely (`endless-instance`): calling `visit` with `Wrap<T>` in place of `T` on each step is rejected. Keep the type argument the same or use a concrete type that does not contain it.

`T` must have values when inferred through a raw pointer, even if the body only tests for null. A pointer to an opaque C type cannot supply `T` there (`valueless-argument`), and an `AnyPtr` is no `Ptr<T>` at all; use the concrete pointer type.

## Constraints

| Constraint | Grants | Notes |
|---|---|---|
| `std::Equality` | `==`, `!=` | See [Equality](#equality). |
| `std::Order` | `<`, `<=`, `>`, `>=` | See [Order](#order). |
| `std::Hash` | `.hash() u64` | See [Hash](#hash). |
| `std::Clone` | `.clone()` | Automatic from the fields (`kova doc ownership#plain-data`); named on a line only beside a hand-written `clone` (`derived-clone`). |
| `std::Error` | the `E` of `T!E` | `kova doc errors#error-unions` |
| `std::Number` | `+`, `-`, `*`, comparisons, literals 0 to 127 | Built-in numbers only. |
| `std::Integer` | Number, `/`, `%`, bitwise, shifts, `T.MIN`, `T.MAX`, `T(x)`, `f64(x)`, hash | Signed integers: `std::Integer & std::Signed`. |
| `std::Signed` | Number, unary `-`, `math::abs` | Literals -128 to 127. |
| `std::Float` | Signed, `/`, `%`, `T.INF`, `T.NAN`, `T.MAX`, `T.EPSILON`, `T(x)`, `f64(x)` | Any float literal. |
| `std::AnyThread` | crossing a `spawn` | `kova doc concurrency#thread-safety` |

- An operation a numeric constraint lacks is `type-parameter` (`T.MAX` or `/` under `std::Number`). A literal that doesn't fit every admitted type is `literal-range`.
- **Conditional implements:** `struct Pair<A, B> implements std::Equality if A: std::Equality && B: std::Equality`. `&` joins bounds of one type parameter, `&&` joins type parameters. `where` is a syntax error.
- The condition says exactly what the compiler-written `==` or `hash` or the hand-written headers need: a missing part is `unstated-condition`, an extra one `unneeded-condition`.

Only `std` can attach interfaces to built-in types with `builtin` declarations (`builtin-line`). To give a built-in value your own interface, wrap it in a struct that implements the interface.

## Equality

`std::Equality` grants `==` and `!=`. Numbers, `bool` and `String` have it. A struct or enum opts in with `implements std::Equality`; the compiler compares fields (and enum tags) if each field has equality. For a custom comparison, write `fn (a: Key) == (b: Key) bool` on your type. The operator reads both operands and returns `bool`.

## Order

`std::Order` grants `<`, `<=`, `>` and `>=`. Integers, floats and `String` have it. For a struct or enum, name `implements std::Order` and write `fn (a: Key) < (b: Key) bool`, true when `a` comes before `b`. Order does not grant equality: use `T: std::Order & std::Equality` if you need both.

On a public type, `implements std::Order` or `implements std::Equality` lets every module use the corresponding comparisons, even in another package. You don't need `pub` on the operator function.

## Hash

`std::Hash` grants `.hash() u64`; keys in `Map` and values in `Set` need it. Integers, `bool` and `String` have it; floats do not. A struct or enum names `implements std::Equality, std::Hash` (`missing-interface` if equality is omitted). The compiler hashes the fields (and enum tag) when it also derives equality and the fields are hashable. If you write equality by hand, also write `fn (a: Key).hash() u64` (`missing-function`). Equal values must have the same hash. For cryptographic hashes, see `crypto::Sha256`.

## Function Values

- A function type drops parameter names: `fn(u32, u32) bool`, `fn(mut List<u32>)`. A method's receiver is parameter 0: `User.younger`, declared `fn (u: User).younger(o: User) bool`, is a `fn(User, User) bool`.
- Operators aren’t function values. Use `xs->sort()` by the type’s order, or pass a function to `xs->sort_by(less)` for a different order (`kova doc collections#sorting`).
- A named function is plain data: store it in a field or a `?fn(...)`. Function values have no `==`.
- Call a function held in a field through a typed local: `r.check(x)` is `field-call`; write `let check: fn(u32) bool = r.check`, then `check(x)`.
- **Anonymous functions** are written in full, `fn(x: u32) bool { return x > min }`, and only as a call argument (`anonymous-place`). They read enclosing locals read-only (`capture-change`) and no capability (`anonymous-capability`: pass `io` as a parameter). One that only forwards its parameters is `anonymous-forward`: pass the name. No function is declared inside a body (`local-function`).
- **A borrowed `fn(...)` parameter** takes a named or anonymous function and may only call it or pass it on. **An `own fn(...)` parameter** may store or return it and takes declared functions only.
- A function returning a view (`in`) is not a value (`view-value`). No variadic parameters: take a slice (`variadic`).

```kova
import std::testing

pub fn count_where(xs: []u32, keep: fn(u32) bool) usize {
    var n: usize = 0
    for x in xs {
        if keep(x) {
            n += 1
        }
    }
    return n
}

test "count above" {
    let xs: [4]u32 = [1, 2, 3, 4]
    let min: u32 = 2
    let n: usize = count_where(xs, fn(x: u32) bool {
        return x > min
    })
    testing::expect(n == 2)
}
```
