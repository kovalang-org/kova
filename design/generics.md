# Interfaces, generics and function values

Part of the [design brief](README.md). Related: [Memory](memory.md) (plain data, `own`, `std::HandleMap` and handles), [Collections](collections.md) (`std`'s containers, sorting), [Expressions](expressions.md) (`==`, `std::Equality`, `std::Order`, `std::Hash`), [Builds](build.md#compilation) (generic code compiled once per type argument), [Concurrency](concurrency.md) (`spawn`, `taskgroup` blocks).

## Interfaces and generics

- **An `interface` is a named set of function signatures, and a type states what it implements on its own definition, with `implements`, and nowhere else.** `Self` stands for the implementing type. The functions that satisfy it are the type's ordinary attached functions, or the operators for `std::Equality` and `std::Order`; there are no `impl` blocks, and another module can't add a conformance, so a foreign type needs a wrapper struct. Why: all of a type's functions come from its own module, and a signature that stops matching fails on the type's line, not at a distant use. Several are separated by commas: `implements std::Error, std::Format`.
- **An interface may extend others:** `interface Shape extends Outline`. A type implementing `Shape` provides `Outline`'s functions too, and writes only `implements Shape`. `std::Io` is concrete and implements the sealed `std::Capability` interface ([Effects](effects.md#effects)).
- **Some interfaces come with every type unnamed; the others are named.** A copy (without a word for plain data, `.clone()` for any other value), `std::Format` and `std::AnyThread` come with every type; a type that holds a raw pointer has `std::AnyThread` only by naming it ([Concurrency](concurrency.md), [C ABI](c-abi.md#a-c-handle)), and a type that writes its own `format` names `std::Format`, so the signature is checked on its line. A declared type has `std::Equality` and `std::Hash` only by naming them ([Expressions](expressions.md)). Of the language's own types, the integers, `bool`, `String` and arrays of hashable items have `std::Hash`; a float, an optional, a list and a slice have none ([Arrays and slices](memory.md#arrays-and-slices)).
- **The compiler writes `format`, `clone`, `==`, hash, and from the encoding walk's marks `serialize` and `deserialize`, for a type that declares none of them**, per interface; the last two are Kova code, checked where a build first reaches them ([Encoding](encoding.md#marks-and-the-functions-the-compiler-writes)).
- **A parameter of an interface type borrows any implementing value, dispatched at run time through a function table; a type parameter constrained by an interface is dispatched statically.** Like every borrow, an interface value can't be stored or returned, so it needs no box and no lifetime. Every table holds the type's `format` after the interface's own functions, so any interface value formats, and `x: std::Format` takes a value of any type ([Strings and slicing](strings.md)).
- **Only a parameter, read-only or `mut`, holds an interface value.** A field, a result, a type argument, an optional, an `own` parameter and a local don't compile, and each error gives a type parameter constrained by the interface in its place. A local adds nothing the parameter doesn't, so the rule has no exception. `==` and arithmetic don't take an interface value: it has only its interface's functions.
- **A rule, not the author, chooses between the two forms.** A type parameter used once, as the bare type of a read-only or `mut` parameter, doesn't compile (`interface-parameter`): the fix writes the interface as the parameter's type, or `std::Format` for an unconstrained one, which a body can only move, drop and format. Exempt, because an interface value would lose something: a `std::Clone` or numeric constraint, whose operations no interface value keeps; an interface that requires a function of the type itself (below); and `std::Error` beside an interface of the module, as `<E: std::Error & Shape>`, since no interface can extend `std::Error` (see Not yet). `std::Error` alone becomes `e: std::Error`. The release optimiser may still specialise a function that takes an interface.
- **Every function of an interface is in its body, with no type parameters and no default body, and no function is attached to an interface.** A table holds one address per function. A generic operation over an interface value is an ordinary function that takes it, `write_line(mut out, text)`, never `fn Writer.write_line(…)`. Each function is declared on a value of `Self`, read-only or `mut`, as `fn (w: mut Self)->write(…)`, or on the type itself (below). An interface has one function of each name, counting those it extends and `format`; two constraints of one type parameter whose functions of one name differ don't compile (`interface-clash`): no type meets both.
- **Only `std::Equality` and `std::Order` have operator members.** `interface Equality { fn (a: Self) == (b: Self) bool }` and `interface Order { fn (a: Self) < (b: Self) bool }` express same-type comparisons; they grant operators on a constrained type parameter, not on interface values. An interface value can hide a different concrete type on each side.
- **An interface may require a function of the type itself:** `fn Self.deserialize(d: mut serde::Deserializer) Self!serde::DeserializeError`. `Self` is only its result, `Self` or `Self!E`, or appears nowhere, as `fn Self.version() u32` ([question 331](#open-questions)). A type implements it with an ordinary function on the type, `fn Order.deserialize(…) Order!…`, or for a generic type `fn Page<T>.deserialize(…) Page<T>!…`. It is called on a type parameter the interface constrains, `T.deserialize(mut d)`, named as a value, `T.deserialize`, or called on the type, `Order.deserialize`, and never through an interface value, whose table holds only the functions declared on a value. It is inherited through `extends`, and a generic type bounded by it, `struct Page<T: Deserialize> implements Deserialize`, implements it for every instance. Why: a body checked once can build a `T` only through a function its bound promises. Rust's associated functions without `self` and Swift's `static func` are this; Go passes a constructor instead. Outside an interface, `Self` names no type.
- **Type parameters are written in `<>` after the name that owns them, and `&` combines constraints:** `struct Map<K: std::Hash & std::Equality, V>`, `fn max<T: std::Order>(a: own T, b: own T) T`, `fn List<T>.new() List<T>`, `fn (xs: mut List<T>)->push(x: own T)`. A function attached to a generic type has the type's constraints without repeating them and may add one on the receiver, `fn (xs: List<T: std::Order>).is_sorted() bool`. Its own type parameters follow its name, `fn (p: Pair<A, B>).mapped<C>(…)`, and all the names are distinct. Naming an instance in the declaration, `fn (p: Pair<u32, B>).sum()`, doesn't compile: there is no specialisation, and the fix is a plain function that takes a `Pair<u32, B>`. A plain function whose first parameter is a generic type, with exactly that type's parameters, is written on that value.
- **A type parameter is named as a type is, and is no other type of the module**, as a local is no other name in its function: `struct Pair<Point>` beside `struct Point` doesn't compile.
- **`Box`, `Option` and `Result` name no type.** Their uses are read as Rust's habits and get the fixes `indirect`, `?T` and `T!E`, so a declaration of one doesn't compile.
- **A generic type implements an interface for the instances its line's condition names:** `implements I if T: A & B && U: C`. One rule for `std`'s types and a program's, for a module's interfaces and for `std::Equality`, `std::Hash`, `std::Order` and `std::Clone`:
  ```kova
  pub struct List<T> implements
      std::Cleanup,
      std::Equality if T: std::Equality,
      serde::Serialize if T: serde::Serialize,
      serde::Deserialize if T: serde::Deserialize,
  {
  pub fn (xs: List<T: serde::Serialize>).serialize(s: mut serde::Serializer) !serde::SerializeError { … }
  pub fn List<T: serde::Deserialize>.deserialize(d: mut serde::Deserializer) List<T>!serde::DeserializeError { … }
  ```
  `List<Order>` is a `serde::Serialize` exactly when `Order` is; `List<fs::FileReader>` is refused where it is passed, and the error names the condition. `Set`, `Map`, `std::HandleMap` and slices state theirs the same way ([Encoding](encoding.md#the-walk-stdserde)). Rust: `impl<T: Serialize> Serialize for Vec<T>`; Swift: `extension Array: Encodable where Element: Encodable`; Go has none.
  - **Spelled `if`**, a keyword already, which reads as the implication it is. `&&` joins the parts, one per type parameter, so `,` only separates interfaces, and `&` joins one parameter's interfaces as in a constraint. Rust's and Swift's `where` is a syntax error whose fix writes `if`. There is no `||` or `!`: a condition says what a type argument implements, never what it doesn't. Past 100 columns the formatter writes one interface a line.
  - **Each function's header states what its own body needs.** The line's condition doesn't flow into the functions as the type's constraints do, because it holds for some of them only: `List` declares `fn (a: List<T: std::Equality>) == (b: List<T>) bool`, and an attached helper with the same need states that constraint too. The left edge of each function tells the truth.
  - **The line says exactly what holds, checked.** A condition is what its functions' headers add, together, beyond the type's own constraints; for a compiler-written `==` or hash, what the fields need, read through each field type's own line (`Id<T>`, which holds no `T`, needs none). A need the line doesn't state is `unstated-condition`; a condition no function needs is `unneeded-condition`. So a reader of the line sees which instances implement each interface, and no instance that has an interface is refused because the line overstated it. For hand-written functions see [question 330](#open-questions).
  - **A condition names a type parameter of the type and interfaces only.** Not an exact type (`if K: String`), a numeric constraint, or `std::Cleanup`, `std::Error`, `std::Format` or `std::AnyThread`, which hold for every instance or none. One implementation per type and interface, written on the type's line, so never added from another module. An interface beside one that extends it may take a condition of its own, as Swift's `Equatable` beside `Hashable`.
  - **A condition per interface, not a bound on the type:** `struct Page<T> implements serde::Serialize if T: serde::Serialize, serde::Deserialize if T: serde::Deserialize`, so a client that only reads `Page<Seen>` needs only `Seen: serde::Deserialize`. A bound on the type stays legal.
  - **An instance is checked by its type arguments, recursively**, reading lines only, never a field or a body: `List<Page<Order>>` by `Page<Order>` by `Order`, and in a generic body by the type parameter's constraints.
  - **`std::Clone` is a constraint only.** A type's hand-written `clone` names it, with the condition its header adds; other types need no line ([Memory](memory.md)).
- **The language's own types implement interfaces by lines in `std`**, read and checked as a struct's line, with ordinary Kova functions beside them:
  ```kova
  pub builtin String implements std::Equality, std::Order, std::Hash, serde::Serialize, serde::Deserialize, serde::MapKey
  pub builtin ?T implements
      std::Equality if T: std::Equality,
      serde::Serialize if T: serde::Serialize,
      serde::Deserialize if T: serde::Deserialize,

  pub fn (v: u32).serialize(s: mut serde::Serializer) !serde::SerializeError { … }
  ```
  So `List<String>`, `?Order` and `Map<String, Order>` implement the walk's interfaces by the rule above, with no wrapper type. Only `std` writes such lines; a program wraps the value in a struct of its own (`builtin-line`). `std::Equality`, `std::Order` and `std::Hash` are named exactly where the compiler gives them: an optional compares by its item and has no hash or order, a float has no hash, `bool` no order. A function on `?T` writes its constraint in parentheses with the item, `fn (v: ?(T: serde::Serialize)).serialize(…)` ([question 332](#open-questions)). `u8` names none of the walk's interfaces, so `List<u8>` is bytes on the wire ([Encoding](encoding.md)). `[N]T` has no line: no Kova body can be written without a length parameter. Rust's `impl Serialize for u32` lives in serde's crate, Swift's `extension String: Codable` in its standard library.
- **Type arguments are always written on a type, and on a function only where its parameters can't give them:** `List<u32>.new()` and `max(a, b)`, but `zero<u32>()` for `fn zero<T: std::Integer>() T`, and `json::deserialize<List<Order>>(own text)`. A struct literal and a pattern write them too: `Heap<T>{ items: own items }`, `Tree<u32>.Leaf =>`.
  - **The function decides, not the call.** A function with a type parameter no parameter holds is named with all its type arguments, in order, everywhere, called or as a value (`let read = json::deserialize<Order>`); there is no `_` and no partial list. Any other generic function never writes them (`type-argument-call`, which also catches Rust's `::<u32>`). An attached function's own follow its name: `Pair<u32, u8>.make<Order>()`, `r->next<Order>()`. A function an interface or the compiler calls, such as `format` or `hash`, declares none of its own; a declared operator has no type parameters of its own either (planned).
  - **Nothing is worked out from where the value goes:** `let orders: List<Order> = try json::deserialize(own body)` doesn't compile (`inferred-type-arguments`). One form per job, and in `return json::deserialize(…)` or `xs->push(json::deserialize(…))` the type would come from a line elsewhere.
  - A written type argument is checked where it is written, against its constraints, and fills the table the arguments fill, so the body stays checked once for any type. Whether `<` after a name starts type arguments is decided by the name's shape ([Names](modules.md#names-calls-and-modules)).
- **A call works out each type parameter from its first argument, in order, whose parameter's type holds it**: `T` from `?T` given a `?u32`, or given a `u32`, which the call wraps. A number literal or `null` takes its type from where it goes, so it is read last; with nothing else to give the type, `let m = max(1, 2)` is typed as a bare literal would be ([Numeric constraints](expressions.md#numeric-constraints)). A later argument that disagrees is a type mismatch, the rule number literals already follow. A narrowed optional borrowed with `mut` for a bare type parameter is borrowed as the narrowest type the other arguments fit: as the optional when one of them is `null`, which ends the narrowing, as in `mem::replace(mut o, null)` ([Memory](memory.md)).
- **Generic bodies are parametric.** A body may use only what its constraints grant, plus move and drop. There is no specialisation and no reflection on a type parameter.
- **A type parameter always moves, and is never plain data**, whatever its type argument: a body moves it, drops it and takes it with `own` ([Memory](memory.md)). A second value is `x.clone()` under `T: std::Clone`, which costs only a copy when `T` is plain data. No constraint names plain data: `T: std::Copy`, or Rust's `T: Copy`, doesn't compile (`plain-constraint`), since whether `let b = a` leaves `a` usable would then depend on a constraint in the signature. The exception is a numeric constraint, `std::Number`, `std::Integer`, `std::Float` or `std::Signed`: only the built-in numbers meet one, so its `T` copies as a number does; it is no interface and never a parameter's type ([Numeric constraints](expressions.md#numeric-constraints)).
- **A constraint lists what the body uses.** `std::Equality` grants `==` and `!=`; `std::Order` grants `<`, `<=`, `>` and `>=` but not `==`, so a body that needs both writes `T: std::Order & std::Equality`; `std::Hash` grants `.hash()`, `std::Clone` `.clone()`; `std::Error` makes `T` the `E` of a `T!E`; the numeric constraints grant arithmetic and literals ([Expressions](expressions.md)). A field, a function, a literal or a `match` on a bare `T` needs one too. Each is checked against the type argument at the call or the written type, and the error names the fix: the constraint, or `implements` on a struct's line. In a generic body, a type that holds a `T` has `==` or a hash when its line names it and `T` meets the condition: `Id<T>`, whose fields hold no `T`, compares with no constraint, and `Pair<T, T>` needs `T: std::Equality`. `indirect` before a type parameter doesn't compile: `indirect` holds a struct or an enum.
- **Declaring arithmetic on a type grants no constraint.** A generic body can use an operator on a known declared type such as `math::Vector3<T>` when its bounds satisfy the declaration, but not on a bare `T` just because some callers supply a type with that operator. `std::Number` and the other numeric constraints still admit only built-in numbers.
- **A type argument has values.** A `T` that a signature takes behind a raw pointer, as `?Ptr<T>`, `Ptr<T>` or `[]?Ptr<T>`, can't be a C struct known only through a pointer (`valueless-argument`, at the call): the body is checked once for any `T`, and may hold, return or copy one. The fix names the type where C hands the pointer over. This is the stricter side: `fn is_null<T>(p: ?Ptr<T>) bool` is refused too, though its body holds no `T`. A `T` that comes from a value is fine, as the missing value of a `!E` given to `testing::expect_err`: inferred, it has no spelling. Written, `Wrap<c::FILE>` doesn't compile.
- **No type holds a bigger instance of itself, and no function calls one.** `enum Nest<T> { …, More { inner: indirect Nest<Pair<T, T>> } }` would need an instance for each size, without end, so it doesn't compile; nor does a function that calls itself, directly or through a cycle, with `Wrap<T>` for `T` (`endless-instance`). The error is at the definition, with or without a caller, as Go's "instantiation cycle" check: a `pub` function no module calls would otherwise pass its library's checks and fail in its users' builds. Calling itself with `T`, with a type that holds no type parameter, or with the type parameters swapped compiles: each makes a few instances.
- **An instance is a type of its own, compiled once for its type arguments** ([Compilation](build.md#compilation)). `Pair<u32, u8>` is plain data, so it is copied; `Pair<u32, String>` isn't, so it moves and has `.clone()`.

```rust
interface Writer {
    fn (w: mut Self)->write(text: String) !IoError
}

struct Buffer implements Writer {  // checked here
    data: List<u8>,
}

fn (b: mut Buffer)->write(text: String) !IoError { … }  // an ordinary attached function

// The type is named once: the interface is the parameter type, dispatched through a table.
fn greet(out: mut Writer) !IoError {
    try out->write("hello\n")
}

// The type is named more than once: a type parameter, compiled once per T.
// A tie gives `b`, as `math::max` does, and `math::min` gives `a`.
fn max<T: std::Order>(a: own T, b: own T) T {  // `own`: one of the two is handed back, the other is dropped
    if b < a {
        return a
    }
    return b
}
```

`std::math`'s `max` is this body with a NaN passed on ([Expressions](expressions.md#stdmath)). Closed sets of types use enums; open sets use function values.

## Function values and callbacks

- **A function type is a declaration with the names removed:** `fn(T, T) bool`, `fn(mut []u8, Kernel)`, `fn(String, http::Client, std::Io) Page!std::IoError`. It carries modes and types, and no parameter names. The value a function is declared on is its first parameter, so `fn (b: mut Buffer)->write(text: String) !IoError` has the type `fn(mut Buffer, String) !IoError`. Parameters and the result follow a declaration's rules: no `T!E` parameter, an interface only as a borrowed parameter, no `own` on a concrete plain-data type; a function that returns nothing has no result, `fn(u32)`. A `!` after the result is part of it: `fn(u32) u8!E` returns a `u8!E`, and a function or an error is `(fn(u32) u8)!E`. A plain-data type argument drops `own`: with `Square` for `T`, `fn(own T)` is `fn(Square)`, since `own` on plain data means nothing and the type would otherwise have two names.
- **A named function value is the name of a top-level function**, as `blur_row`, `http::percent_encode`, `Buffer.write` or `Pair<u32, u8>.first`. It is a plain code address: plain data, copied, stored in a struct, made optional with `?fn(…)` ([Memory](memory.md)). It has no `==`, and the error says to hold an enum that names each function; `${f}` writes its type, as `fn(u32) bool`. A generic function used as a value takes its type arguments from the function type wanted, as in Go: `apply(math::sqrt, x)` with a `fn(f64) f64` parameter passes `math::sqrt<f64>`. A bare generic name with no such type is no value, and one with a type parameter no parameter holds writes its type arguments, `json::deserialize<Order>`.
- **A function `std` defines on a built-in type can be used as a value**, as `String.read_key`, `String.contains` or `u32.deserialize`, under the same rules as a function on a declared type. The compiler’s own functions, such as `String.from`, `u32.parse` and `f32x4.filled`, are not values yet: to pass one, declare a function that calls it.
- **An anonymous function is a declaration without its name, `fn(a: User, b: User) bool { … }`, and is only ever an argument.** Its header is written in full, exactly as the parameter's function type asks (`anonymous-header`); the body has braces and explicit `return`, and one that takes nothing starts `fn()`. So a function has one spelling, named or not, and a reader of the call sees what `a` is. Rust's `|a, b| { … }`, Go's `func(a, b int) bool { … }` and JavaScript's `function` and `=>` forms don't compile, and the error gives the header with the parameter's types. Its written types fix the type parameters of its parameter's type that no other argument gave: `make(fn() u32 { return 7 })` for `fn make<T>(f: fn() T) T` gives `T` a `u32`.
- **No function is declared inside a body** (`local-function`). It is declared at the top level, where it reads only its parameters, or written without a name where it is passed. A second place to declare a function would bring a second question with each one, whether it reads the body around it, and the call that passes it would show a name and not the operation.
- **An anonymous function reads the names of the body it is written in, borrowed read-only for the call it is passed to.** It has no capture list: its body, at the call, shows what it reads. It is never bound to a local, stored, returned or spawned (`anonymous-place`), and it captures nothing `mut` or `own`: it assigns, moves and borrows with `mut` nothing outside itself. The call it is passed to may not change or take what it reads, as `xs->sort_by(fn(a: u32, b: u32) bool { … xs … })` would, and neither may a later argument of that call, since the function runs once every argument is evaluated. It reads a name whole, never a value with a part moved out. It is a function of its own: `return` leaves it, a `break` in it leaves no loop around it, and its names shadow none of the body around it.
- **An anonymous function runs during the call it is passed to, on the task that makes the call.** No `std` function runs one on another task, and `spawn` takes a declared function ([Concurrency](concurrency.md)). So it answers a question the callee asks, an order, a test, a change to the item it is handed, and does none of the caller's work: changing the caller's state or doing I/O is a loop written in place ([Control flow and forms](control-flow.md)).
- **A callback reaches I/O only through a capability it is handed as a parameter**, as `fn(Line, std::Io)`: the function that calls it takes `io` and passes it on, so its own call shows `io`. An anonymous function reads no capability from the body around it ([Effects](effects.md#effects)).
- **An anonymous function that only passes its parameters on doesn't compile** (`anonymous-forward`): `users->sort_by(fn(a: User, b: User) bool { return a.younger_than(b) })` is `users->sort_by(User.younger_than)`, with or without a `try` on the call. A body that passes them in another order, adds an argument or calls a generic function compiles.
- **A function-type parameter is only called or passed on.** It may hold an anonymous function, so binding it to a local, storing it, returning it, spawning it or giving it to a type parameter doesn't compile. A `?fn(…)` parameter and a `mut` function-type parameter, a place the callee may give another function, hold a declared function only. For the same reason, a generic function that borrows a parameter whose type is a type parameter, `fn Wrap<T>.give(x: T)`, is no value where `T` is a function type; one that takes it with `own` or `mut` is ([question 333](#open-questions)).
- **A function keeps a function it is given only through an `own` parameter**, as `fn Heap<T>.new_by(less: own fn(T, T) bool) Heap<T>`. Such a parameter holds a declared function, a plain code address, which the body may store or return; an anonymous function passed for it doesn't compile, nor does a borrowed function-type parameter passed on to it. A function type says it too: `Heap<u32>.new_by` is a `fn(own fn(u32, u32) bool) Heap<u32>`. `own` means "kept", as for any type, and it is where stored functions with a context will be taken when they come, with nothing written changing. One the body never keeps gets `unused-own`, whose fix borrows it. This is the one `own` on plain data ([Memory](memory.md)); crossing a [`#c(blocks)` boundary](c-abi.md#c-wrapper-marks) also uses it.
- **A function that borrows a parameter stands where a function type says `own`:** `Job.log`, declared `fn (j: Job).log()`, is passed for a `fn(own Job)`, and the caller of the value drops the job after the call; one that takes it with `mut` stands there too. So a callback that only reads what it is handed takes no `own`. Only a function's name stands so: a value of type `fn(Job)` is no `fn(own Job)`, since that would need a function made for each value at run time.
- **A function that returns a view is no function value**: a function type has no parameter names for `in` to refer to.
- **A callback gets context in one of two ways, and never as extra arguments beside it.** An anonymous function reads the body around it; a declared function passed by name gets what the function that calls it hands it, and nothing else. There is no pack: no `...Args`, and no call written as a function followed by its arguments, as `retry(3, fetch, url, client, io)` (`pack`). Such a call never shows the call that runs: the function and its arguments are siblings in another call's list, nothing marks where the outer call's own arguments end, and what happens to each value takes two signatures to work out. A struct can't hold a borrow or a capability, so no single context value could stand in. There are no variadic parameters either: many values of one type are one slice, `xs: []u32` (`variadic`, which also catches Go's `sum(xs...)`).
- **What a pack carried has three homes.** A call on another task is a `spawn` line, the call written whole ([Concurrency](concurrency.md)). Work for each item, a second try and a walk are `for` loops in place, where `mut`, `try`, `break` and `io` work as anywhere ([Control flow and forms](control-flow.md)). A question a function asks its caller is an anonymous function.
- **Naming a type instance fixes only the type's parameters in an attached function value:** `Pair<u32, u8>.mapped` takes its own type arguments from the wanted function type, as a plain generic function does. `T.f` of a type parameter an interface constrains names the type argument's `f`; `Shape.area` of an interface calls through the table of the value it is given.
- **Operators aren't function values.** A comparison under `T: std::Order` is written `a < b`, not handed around by name; [sorting](collections.md#sorting) can take the type's order directly.
- **A function held in a field, or returned by a call, is called through a local:** `let less = h.less`, then `less(a, b)`. `h.less(a, b)` always means a function attached to the type of `h`, and `scaler(true)(1)` doesn't compile: only a name is called, so a reader of `f(x)` finds `f` declared as a function or a local. A `?fn(…)` is called where a test shows it holds a function.
- **A C function pointer is no function value.** Its type is C's own or an `export fn` type, as `export fn(?AnyPtr, []u8)`, and it is called with `ptr::call` ([C ABI](c-abi.md#c-structs-unions-and-function-pointers)).
- **A release build compiles a function that takes a callback once for each callback known at a call**, an anonymous function or a declared one such as `User.younger_than`, so the optimiser can inline it, as Rust and C++ copy a function per closure. The cost is the code of each copy ([Builds](build.md#costs-accepted)); nothing written depends on it.

```rust
// A declared function, by its name: it has the type the parameter asks for.
users->sort_by(User.younger_than)

// An anonymous function: it reads `scores`, borrowed for the call.
users->sort_by(fn(a: User, b: User) bool {
    return scores[a.id] > scores[b.id]
})

// A change to the item the map hands over. `update` is declared
// fn (m: mut TreeMap<K, V>)->update(key: K, change: fn(mut V)) bool
groups->update(1, fn(xs: mut List<u32>) {
    xs->push(10)
})

// A second try is a loop: the error of the last try is the one passed up.
for _ in 0..<2 {
    let page = fetch(url, client, io)
    if page.error == null {
        return page
    }
    …  // wait before the next try
}
return try fetch(url, client, io)
```

Custom sorting and `std`'s containers and their lookups are in [Collections](collections.md).

## Costs accepted

- **A foreign type can't be made to implement your interface** without a wrapper struct.
- **A reader has to open an interface to learn what it extends:** a type's line that names `Shape` doesn't name `Outline`.
- **No collection of mixed types behind one interface.** Closed sets use enums; open sets use function values.
- **A helper over an interface is a free function:** `write_line(mut out, text)`, never `out->write_line(text)`.
- **Static dispatch is not guaranteed for a function that takes an interface parameter.** The release optimiser may specialise it.
- **Arithmetic on a declared type isn't available through a numeric constraint.** (planned) A `[]math::Vector3<f64>` doesn't get `xs.sum()`, and a scalar `lerp` generic over a numeric constraint can't take vectors. Sum the vectors in a loop or use the vector's own `.lerp` for interpolation.
- **`std::Order`, `std::Equality` and `std::Hash` are written in full** in every constraint.
- **Every use of a generic type writes its type arguments,** in a pattern too: `Tree<u32>.Leaf =>`, where the value matched already fixes them.
- **Changing a signature flips its callers:** dropping the last parameter that holds `T` makes type arguments required at every call, and adding one forbids them.
- **A conditioned interface repeats its condition on each function that serves it**, and a generic type that compares writes `implements std::Equality if A: std::Equality && B: std::Equality`, and again for `std::Hash`.
- **Two types that hold each other can carry an overstated condition between them:** each line is checked against the other's, so both may say `if T: std::Hash` with no field that hashes a `T`. The result is refused instances, never a wrong `==`.
- **A cycle of ever bigger instances that no call names**, as through a constraint's function or a compiler-written `==`, is found as instances are made, so only once something calls it.
- **A function that returns a view can't be passed as a callback.**
- **A declared function passed as a callback gets no context**, only what the function that calls it hands it.
- **No function forwards a call.** `timed(f, …)`, `retry(n, f, …)` and a function shaped like `spawn` can't be written: each use writes the loop, or the lines around its call.
- **A callback does I/O only if the function that calls it takes `io` and hands it on**, so a library whose callback may do I/O shows `io` on a call that otherwise does none.
- **No stored callback with context until owned interface values.** A stored function names a declared function, so a heap ordered by an outside table, or a table of event handlers with differing state, can't be written: `Heap<u32>.new_by(fn(a: u32, b: u32) bool { … })` doesn't compile.
- **An anonymous function changes nothing around it.** A sort can't count its comparisons, and `counts->update(key, …)` can't add to a total its caller holds: the caller writes the loop, or makes the change after the call.
- **An anonymous function writes the types its parameter already fixes**, twice over for a comparator: `fn(a: std::Handle<Node>, b: std::Handle<Node>) bool` for a list of handles.
- **A function held in a field, or returned by a call, takes a line to call**, through a local.
- **A function value has no `==`:** a program that tells callbacks apart holds an enum beside them.

## Alternatives considered

| Idea | Why not |
|---|---|
| Structural conformance, as Go's interfaces | Accidental conformance, and a signature change breaks a distant use rather than the type |
| Conformance declared outside the type, in the interface's module or a third, as Rust's `impl` or Swift's extensions | A type's functions would come from several modules, which is extension methods |
| The author choosing static or dynamic dispatch per function, as Rust's `impl Trait` and `dyn Trait` | Two ways to do one job; a rule picks by how often the type is named |
| A local that holds an interface value, as Go's `var w io.Writer = f` | A case in the view checks, and a reader of a local has to know it is a borrow; the parameter it came from already holds it |
| Generic functions in an interface | A function table holds one address per function |
| Functions attached to an interface, or default bodies, as Rust's provided trait methods | `x.f()` would search every interface a type implements, and a type's own function of the same name would be called or not depending on the static type |
| Full variadic generics, as C++'s parameter packs | Too large for a spec meant to fit in context, and hard to check once at the definition |
| Type parameters in the ordinary parameter list, as Zig's `comptime T: type`, with type arguments at every call | The declaration lists three parameters where the call passes two, and every call carries more tokens |
| A type argument written on any generic call, as Rust's `max::<u32>(a, b)` | One form per call: where the arguments give a type parameter, the call doesn't name it |
| `_` for a type argument a parameter gives, as Rust's `query_as::<_, User>`, or only the unheld ones written | A partial list, the only one in the language, and the reader looks up which parameter each is |
| Type arguments taken from where the value goes, as Rust's `let n: u32 = zero()` | `return zero()` or `xs->push(zero())` would take the type from a line elsewhere |
| `+` to combine constraints, as Rust's | `&` reads as "and", as in TypeScript, Java and Swift |
| A pattern without type arguments, `Tree.Leaf =>`, as Rust infers them | A second spelling of the type. Loosening later breaks nothing written |
| `std::Copy` as a constraint, as Rust's `Copy` bound | Whether `let b = a` leaves `a` usable would depend on a constraint in the signature; `.clone()` is the true word when `T` may be a `String`, and costs a copy on plain data |
| A condition on the interface's own `impl` line, as Rust's `impl<T: Serialize> Serialize for Vec<T>`, separate from the type | A type's interfaces in two places, where the rule is its own definition and nowhere else |
| The line's condition flowing into the functions, as a Rust `impl` block's bounds do | A condition holds for some functions only, so a helper with the same need wrote it where the interface's own function didn't: the left edge contradicted itself |
| `where` before a condition, as Rust and Swift | `where` bounds the whole type in Swift's and C#'s declarations; `if` is a keyword already and reads as the implication |
| A condition with an exact type, a negation, `\|\|`, or two implementations chosen by condition, as Rust's specialisation and negative impls | An instance's own implementation is the specialisation the generics rule refuses; Rust's `where` needs a solver, and its errors name chains |
| Owned, storable closures, as Rust's `Box<dyn Fn>` or Go's `func` values | What an anonymous function borrows would have to outlive the call; a stored value with a context needs an owner and a type. See Not yet |
| An anonymous function without written types, Rust's `\|a, b\| { … }` | A second spelling of a function, and what `a` is would show only in the signature of the function it is passed to. Blind reviewers saw no gain for it |
| Expression-bodied anonymous functions, as Rust's `\|a, b\| a < b` | Braces and `return` keep one body form and make exits visible |
| A function declared inside a body, as nested functions in Go, Python or Rust | A second place to declare a function, with a second question each time, whether it reads the body around it; the call that passes it shows a name, and the operation is lines away |
| Capture lists, as C++'s `[&scores]` or PHP's `use ($scores)` | Syntax for what the body shows already; a read-only borrow for the call needs no list to be safe |
| Capture-free anonymous functions only, as a C function pointer | An order read from an outside table could not reach the table: about one comparator in six in Go and Rust projects reads a name of the function around it |
| One context value for a callback, as Zig's `std.mem.sort(T, items, context, lessThan)` | A struct can't hold a borrow or a capability, so one value carries too little, and every function that takes a callback would need a twin that takes the context |
| A function and its arguments passed together, as C++'s `std::thread(f, a, b)` or `retry(3, fetch, url, client, io)` | The call that runs is never written: nothing marks where the outer call's arguments end, the item the library supplies shows nowhere, and each value's fate takes two signatures |
| A macro that takes a call and runs it again, as `retry!(3, fetch(url, client, io))` | A second way to abstract beside functions, with its own rules for what is evaluated once |
| An anonymous function that reads a capability, as `for_each(…, fn(conn: Connection) { handle(conn, app, io) })` | A call with no `io` among its arguments could then do I/O. A task is a `spawn` line, and retries and walks are loops |
| An inline task body with a parameter and capture list, as `tasks.spawn() \|conn, io\| { … }` | The list mixes values the library supplies with values from the scope, and what the task moves or borrows shows nowhere ([Concurrency](concurrency.md)) |
| Parameter names in function types, as Go allows | One spelling of a function type |
| Calling a function held in a field, `h.less(a, b)`, or any expression, `scaler(true)(1)` | `h.less` reads as a function attached to `h`'s type; through a local's name, a reader of `f(x)` finds `f` declared as a function or a local |

### Not yet

- **Owned, storable interface values**, as `indirect Interface`: a collection of mixed types behind one interface, and stored callbacks with context (closures). They would take care to keep a capability from hiding in a stored value; programs that need a table of event handlers or a heap ordered by an outside table would bring them.
- **More of `Self` in an interface:** `own Self`, `Self` as another parameter's type in an ordinary member (`fn (a: Self).overlaps(b: Self) bool`), bodies, associated types and interfaces with type parameters. Widening breaks nothing written.
- **An interface that extends `std::Error`**, after which `<E: std::Error & Shape>` used once would get the fix `interface Both extends std::Error, Shape`.
- **`fn is_null<T>(p: ?Ptr<T>) bool`** with an opaque C struct for `T`: it needs a rule for a body that holds no value of a `T` kept behind a pointer.
- **An anonymous function for a `?fn(…)` parameter**, which would then have to be taken with `own ?fn(…)` wherever it is stored.
- **A value of type `fn(T)` passed for `fn(own T)`**, which needs a function made per value at run time, a closure.
- **`in` on a function type**, so a function that returns a view can be a value.
- **`==` on function values, and a name in `${f}`.** Adding them breaks nothing written.

## Open questions

### Question 330: a hand-written function's condition: exactly what its header needs, or at least

The line is exact for the `==` and `hash` the compiler writes. A type's own functions state their needs on their headers; may the line's condition say more than they need? Kova follows A until this is settled.
```kova
struct Label<T> implements serde::Serialize if T: serde::Serialize { name: String, tag: T }
fn (l: Label<T>).serialize(s: mut serde::Serializer) !serde::SerializeError { try s->write_text(l.name) }
```
- **A: exact for every function** (recommended): `unneeded-condition` here. One rule for the compiler's functions and a program's, and the line never means "at least"; but a writer can't reserve an interface for some instances on purpose.
- **B: the line covers the headers, more allowed:** `Label<Socket>` then isn't a `serde::Serialize`, though nothing in its body needs it. Room for a meaning the bodies don't show, at the cost of a line that no longer says what holds.

A is easier to reverse: B accepts more programs.

### Question 331: a function an interface requires of the type itself that gives no `Self`

An interface may require a function that builds the type, `fn Self.parse(…) Self!E`. May it instead require a fact of the type, `interface Versioned { fn Self.version() u32 }`, called `T.version()` with no `T` at hand? Kova follows A until this is settled (`tests/cases/generics/type_functions`).
- **A: allowed** (recommended), any result, `Self` still only as the result. A generic body reads what each type says of itself, as Rust's associated functions and Swift's `static func` allow; but a function on the type is no longer always a constructor.
- **B: refused, the result is `Self` or `Self!E`.** Every `fn Self.f` builds a `T`; the fact goes in a function value the caller passes.

B is easier to reverse: B to A breaks nothing.

### Question 332: where a function on `?T` writes the constraint it adds

`std` attaches `serialize` and `deserialize` to `?T`, each needing its item to implement the interface, and each function's header states its own need; `?T` has no `<>` for the constraint to go in. Kova follows A until this is settled; only readers of `std/builtin.kova` and `kova doc` meet it.
- **A: in parentheses with the item** (recommended): `fn (v: ?(T: serde::Serialize)).serialize(…)`, beside the type parameter as `List<T: serde::Serialize>` puts it, with parentheses no other type has.
- **B: after the `?`, bare:** `fn ?T: serde::Deserialize.deserialize(…)`, which reads as a path, `serde::Deserialize.deserialize`.
- **C: from the line, unwritten:** `fn (v: ?T).serialize(…)`, the shortest, but the left edge no longer says what the body needs.

### Question 333: a generic function that keeps an `own T`, as a value where `T` is a function type

`Wrap<fn(u32) u32>.give` for `fn Wrap<T>.give(x: T)` is refused: an anonymous function might reach a parameter that stores it. With `own`, the value's type keeps the `own`, which admits declared functions only: `let keep: fn(own fn(u32) u32) fn(u32) u32 = pass_on`, then `keep(doubled)`. Kova follows A until this is settled (`tests/cases/generics/function_values`).
- **A: a value** (recommended) where the parameter is `own` or `mut`, as `fn pass_on<T>(x: own T) T`. One rule, the one `own fn` parameters have, decides what a callback parameter holds.
- **B: refused** for any type parameter given a function type, whatever its mode: one rule for every type parameter, but it refuses a sound program.

B is easier to reverse: B to A breaks nothing.

### Deferred until a program needs it

146. **A callback that changes its caller's state.** An anonymous function changes nothing around it, and a declared one gets no context, so `counts->update("apple", tally, mut seen)` has no form: the caller makes the change after the call, or writes the loop. The candidate is an anonymous function marked `mut` for a `mut fn(…)` parameter, as `tree.walk(mut fn(node: Node) { out->push(node.key) })`: sound, since none runs on another task and the call can't touch what it changes, and adding it breaks nothing written. It costs bodies that grow and then want `try` and `break`, which can't cross one. A writable result already answers `update`: `counts->at("apple").* += 1`.
