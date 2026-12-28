# The standard library's collections

Part of the [design brief](README.md). Related: [Generics](generics.md) (interfaces, function values as comparators and tests), [Memory](memory.md) (`std::HandleMap` and handles, writable results, [arrays and slices](memory.md#arrays-and-slices)), [Expressions](expressions.md) (`==`, `std::Equality`, `std::Order`, `std::Hash`), [Strings and slicing](strings.md) (a `String`'s functions).

## The standard library

- **One function per job: where a function would be another with an argument fixed, only the general one exists, and there are no aliases.** `new()` is `List<T>.from([])` with its argument fixed, and `clear()` fixes `keep_first(0)` under a name every container shares. The [natural sort](#sorting) is another exception. Another language's name for a `std` function gets a fix that names Kova's: `length` and `size` give `len()`, `retain` gives `keep_where`, `VecDeque` gives `List`, and so on.
- **A `List`, `Map`, `Set` or `std::HandleMap` is made empty with `new()`, which allocates nothing, and `reserve(n)` makes room for `n` more**, as Rust's `reserve`: a caller about to add `n` asks for what it adds without reading `len()`. No constructor takes a capacity, because a bare number after `new` reads as a length, as in C++'s `vector<int>(16)`. `std::Channel<T>.new(capacity)` keeps its number: a channel's capacity is its behaviour, not a hint.
- **`clear()` drops every item and keeps the room**, as Rust's `clear`: a scratch container is cleared for each use, not made anew, which would allocate and grow again. Freeing the room too is an assignment, `xs = List<T>.new()`.
- **The bare names `List`, `Map`, `Set` and `String` are the language's own; every other `std` container is named with `std::`**, as `std::HandleMap`. Other containers are built from these, not added to `std`: a linked list is a `List` or a `std::HandleMap` of links, a bitset a list of `u64`, a multimap or a counter a `Map`, a trie or a graph a program's type over a `std::HandleMap`, a concurrent map a `std::Mutex` around a `Map`. A sorted map and set wait ([question 304](#deferred-until-a-program-needs-it)).

A `List<T>` is written in Kova ([Builds](compiler/build.md#implementation)):

- **Items go into a list as any value goes into an `own` parameter:** an owner moves in, plain data is copied, and a copy of an owner is written `.clone()`. Nothing in `List` clones unasked but `xs.clone()` and `List<T>.filled(n, x)`, `n` clones of `x`, whose name says the copy; with one owner per value, Python's `[[]] * n`, every row one list, can't be written. `List<T>.from(items: own []T)` moves the items in, as Rust's `Vec::from([…])`: a writer who expected a copy gets a compile error rather than a silent deep copy, and a file or a socket can be put in a list, which C++'s copying `initializer_list` can't. `xs->append(items: own []T)` moves an array, a literal or an owned list onto the end; a borrowed list or slice of plain data is copied in, as `out->append(s)` puts a `String`'s bytes on a byte list, and a view of anything else needs `.clone()`.
- **A list keeps room at both ends, so it is the queue and the deque too.** `xs->pop_first()` hands back the first item, a `?T`, as `pop` the last, and moves nothing. Items move back to the front only when a `push` finds no room after the last item and the gap is at least the count, so a pop from the front is O(1) averaged, as a `push` is. A breadth-first search is `for let node = queue->pop_first() { … queue->push(next) }`, and indexing, slicing, `sort` and loops work on a queue because it is a list. There is no `push_first`: it is `insert_at(0, x)`, O(1) averaged. Why: Python's `deque` exists for the trap `list.pop(0)` is; this removes the trap instead of adding a type with a second spelling of every operation and a rewrite of every use when a list becomes a queue. Go's one sequence type is its queue too; Go's collector frees the room before the first item, where Kova keeps the start to free it.
- **Edits name what happens to the items.** `xs->insert_at(i, own x)` and `xs->remove_at(i) T` shift the items on the shorter side of `i`, O(min(i, n − i)), and `remove_at` hands the item back, as `pop` does. `_at`, because a reader took `remove(3)` for removing the value 3, which compiles on a list of numbers: Python, C# and Kotlin mean the value, Rust and Java the position. `xs->keep_first(n)` keeps the first `n` items and drops the rest; `xs->drop_first(n)` drops the first `n` and moves the start past them; a run from the middle is the two in turn. Rust's `truncate(n)` leaves a reader unsure whether `n` stays or goes, and has no partner for the front. `xs->keep_where(keep: fn(T) bool)` keeps the items the test passes, in order, in one pass, as `filter` and `retain` keep. `xs->reverse()` reverses in place, as `sort`. A position past the range panics with both numbers, as `xs[i]` does.
- **Reading is defined once, on `[]T`, so an array, a slice and a list have the same functions** ([Arrays and slices](memory.md#arrays-and-slices)): `xs[i]`, `len()`, `get(i)`, `==`, `for`, slicing, `.clone()` and `join(sep)` on `[]T`; `swap` and `reverse` on `mut []T`. The [sorting functions](#sorting) also take a writable run, as in `xs[1..]->sort()`. `List` adds only what grows, shrinks or owns.
- **A search for a position is `index_of`, wherever Kova searches** (a `String` too): `xs.contains(x)` and `xs.index_of(x) ?usize` for `T: std::Equality`, `xs.index_where(test) ?usize`, and `starts_with(run)` and `ends_with(run)`. Readers took `find` for the item, as TypeScript's `find` gives. Whether any item passes is `index_where(test) != null`, with no `any` beside it; an `index_of` only compared with null gets the fix `contains`.
  - **Bytes are searched as fast as a string's.** Of a `[]u8`, the compiler writes both bodies (`core/recipes.kova`), as it writes a byte slice's `==`: a short run is compared byte by byte, and a longer one goes to the runtime's search, which `String.index_of` uses. The bound, 16 bytes, is about where the call pays for itself; past it a match on the first few bytes costs a few cycles more than the loop would. Any other item keeps the loop `std` declares.
- **`xs.binary_search(test: fn(T) bool) usize` gives the first position whose item passes**, where the items fail and then pass, as a list sorted by what the test reads; `xs.len()` when none does. One function covers inserting in order, a run between two bounds and a lookup. The test shows `>=` or `>`, the difference between the lower and upper bound that readers mix up, and a list of records sorted by a field needs a test anyway. As Go's `sort.Search` and Rust's `partition_point`; unordered items give some position, the same every run.
- **`xs.get(i)` gives a `?T in xs`, null past the end, and `xs[i]` an item that must exist.** `xs.get_last()` gives the last item or null, because `xs.get(xs.len() - 1)` reads as handling the empty case yet panics there first; that spelling compiles, but `get_last` is the one to write. `get` is Kova's word for the read that may be absent, as `m.get(key)`, where a bare `last()` is optional in Rust and throws in Kotlin. There is no `first()`: `xs.get(0)` is as short and as safe.
- `xs->swap(i, j)` exchanges two items, which `mem::swap(mut xs[i], mut xs[j])` can't, since two items of one list may be one. `xs.clone()` clones each item, and a list moves. `==` compares the items in order, where `T: std::Equality`.

`std`'s modules with functions are Kova too: `std::testing` (`expect`, `expect_near`, `expect_wire`; a failure panics at the call's line, [Tests](tooling.md#tests)), `std::ascii`, `std::path` ([Paths](effects.md)) and `std::mem` (`mem::replace`, `mem::swap`, [Memory](memory.md)). The rest of the `std` surface is question 64, in [Effects](effects.md#open-questions); a `String`'s functions are in [Strings and slicing](strings.md).

**A container reached by key, `std`'s or a program's, has one lookup per job, and the call's mark says read or write.** `[]` takes only a position in a run ([Control flow](control-flow.md)), so a `Map`, a `std::HandleMap` and a program's container name their lookups:

```
#also_mut
fn (m: TreeMap<K, V>).at(key: K) V in m { … }     // .at, and ->at: mut V in m
#also_mut
fn (m: TreeMap<K, V>).get(key: K) ?V in m { … }   // .get, and ->get: ?mut V in m

let n = tree.at(k)                    // must exist, else a panic
tree->at(k).count += 1                // the same entry, changed
tree->at(k).* = v                     // the whole value: .* as through any place
let e = mut tree->get(k)              // may be absent: null, or a writable place
```

- **`at` names an item that must exist, and panics where there is none; `get` an item that may be absent, an optional.** `.` reads and `->` writes, as on every call ([Memory](memory.md)). `get` is the optional read in Rust, Python, Zig and JavaScript's `Map`; `at` the checked one, as C++'s `vector::at`. `m[k]` on a type with `at` doesn't compile (`key-index`), and the fix gives `.at` or `->at` by its use.
- **`#also_mut` on a read-only function or iterator that returns a view of its receiver also declares its writable twin**, `->f`, which returns the same place as `mut T in m` (`?T` becomes `?mut T`, `T!E` becomes `mut T!E`). One declaration, one body, one comment; the compiler checks the body again with the receiver writable, so the two can't differ, and `kova doc` lists both headers. It is opt-in, never inferred from `in`: a writable result is the API's choice (a sorted tree's key must not be written), and an edit to a body must not take `->` from callers. A lookup that changes the container takes a name of its own (an LRU cache's `->get`, which moves the entry to the front). Why: a writable `m->at(k)` alone made reads in a read-only function need `mut` on the receiver, which spreads to every caller (24 of 65 handle-map lookups in the cases), and a second name, Rust's `get_mut`, says twice what `->` says, with two bodies that may drift.

A `Map<K: std::Hash & std::Equality, V>` is written in Kova too:

- `m->put(own key, own value)` is the only insert, and a key that has an entry keeps it, with the new value; `.get`, `.at` and their `->` twins; `m->remove(key)` hands back a `?V`; `m.contains(key)`; `m.len()`. A count that may meet a new key is one lookup:
  ```
  let n = mut counts->get(word)
  if n == null {
      counts->put(word.clone(), 1)
  } else {
      n.* += 1
  }
  ```
- **A walk, `${m}` and a JSON object follow the order the keys were put, through removals.** Removing the last entry can shorten the list instead of leaving a hole. A walk skips any holes, and the map closes them in O(n) time once they reach half the list. Why: every report, failed `expect` of a comparison and document written again prints in this order, and an order a removal changes, the last entry moved into the gap as Zig's `swapRemove` does, made a reader work out which entry moved where. Python's `dict` keeps it; Rust programs reach for `indexmap`. The order itself costs nothing: the entries are a list, so that a walk is the same every run under a seeded hash.
- `for e in m.entries()` reads each entry in place, `e.key` and `e.value`, a `std::MapEntry<K, V>`; `for v in mut m->values()` changes each value in place. Only the value is ever writable: the body could otherwise write the key the table finds it by. `m->keep_where(test)` is a list's. `(own m).into_list()` hands the entries over as a `List<std::MapEntry<K, V>>`, copying nothing: the end of "count, then rank".
- **A key's hash is seeded once per process, from the system**, as Go and Rust do, so keys chosen to collide can't make a map quadratic, a denial of service where keys come from outside. A walk follows insertion order, so the seed changes timing, never output. Under `kova test` the seed is the test's own, derived from its name ([Tooling](tooling.md#tests)), so a `.hash()` a test reads is the same on every run and its pass can be reused. The read is `std`'s own, not through `io` ([Effects](effects.md#effects)).
- `m.clone()` clones each key and value. `==`, where `V: std::Equality`, is true for the same keys, each with an equal value, in any order.

A `Set<T: std::Hash & std::Equality>` is written in Kova too:

- **A set is a map's keys alone:** it has `Map`'s functions wherever the job is the same, holds no values, and each entry is the size of its key, so a `Map<T, bool>` is never the way to write one. `s->add(own x)` gives back nothing, as `put` (an equal item already held stays, and `x` is dropped); `s->remove(x)` hands the held item back, a `?T`; `s.contains(x)`; no `get` or `at`, since the item found equals the one asked with. `for x in s.items()` walks in the order added, never `mut`: an item can't change while the set finds it by its hash. `Set<T>.from`, `keep_where` and `(own s).into_list()` are a list's and a map's; `${s}` writes the items in brackets; `==` holds for equal items in any order.
- **No `union`, `intersection`, `difference` or `is_subset`.** An intersection is `a->keep_where(fn(x: T) bool { return b.contains(x) })`, in place, cloning nothing, and a difference the same with `!`; a union is a loop, `for x in b.items() { a->add(x.clone()) }`, its clone on the line. As new sets, each would clone every item where the line shows none; Go has none either.

A `std::HandleMap<T>` and its `std::Handle<T>` are written in Kova too (why handles: [Memory](memory.md)):

- **A handle map is a map whose keys it hands out, so a missing handle is a bug.** It has `Map`'s functions wherever the job is the same, and differs only where that rule makes it: `m->add(own x)` gives the handle (`add`, not `put`, because it picks the key); `m.at(h)` and `m->remove(h)` panic on a stale handle, and `remove` hands back the `T`, not an optional, since a double remove would otherwise pass silently; `m.get(h)` gives null for a stale handle, and `m.contains(h)` tests one. Underneath it is no hash table but a list of slots, each a value and a generation, so `m.at(h)` is an index and two comparisons. Odin's `core:container/handle_map` is the same structure.
- **A handle is plain data**, an index and a generation, each a `u32`, with `std::Equality` and `std::Hash`, so it can be a map's key or a set's item. Only `add` makes one. A slot a removal empties is used again with the next generation, so every handle to the removed value is stale. Each map xors its generations with a salt of its own, so a handle of another handle map of the same type is caught almost always. `clear()` keeps the room and makes every handle given before stale.
- `for e in m.entries()` walks the values in slot order, `e.handle` and `e.value`; `values()`, `keep_where` and `clone` are a map's. `==` holds where equal values are in the same slots with the same generations.

A `std::MinHeap<T: std::Order>` and a `std::MaxHeap<T: std::Order>` are written in Kova too:

- **Two types, and the direction is in the type's name**, so it shows wherever the type is written, a field `timers: std::MinHeap<Timer>` or a parameter, not only where the heap is made. Rust's and C++'s heaps give the largest first and Python's and Java's the smallest, so a bare `pop()` is misread by half the readers. "Min-heap" and "max-heap" are every programmer's words.
- **The order is `T`'s `std::Order`, and nothing is stored:** an order read from an outside table can't be stored (no closures), so the item carries its key and compares it in the item's `<`. One way to order a heap.
- `new()`, `reserve(n)`, `push(own x)`, `pop() ?T`, `peek() ?T in h`, `len()`, `clear()` and `append(items: own []T)`, O(n) into an empty heap. A heap drains in order with `for let job = h->pop() { … }`.
- **Equal items come out in no promised order, the same every run**, as in Rust, C++, Java, Python, Go and C#. First in, first out would cost a sequence number per item, doubling a `MinHeap<u32>`; a program that needs it uses the number as a tie-breaker in its item's `<`.
- **A float NaN pushed panics:** in an instance whose `T` is `f32` or `f64`, `push` and `append` test each item, since a heap holding a NaN gives items out of order with no error. Rust refuses floats as heap items, which leaves out float priorities and times; Go and C++ misorder silently. A struct whose `<` reads a NaN field isn't caught, and a sort doesn't check for NaNs either.
- Not given: changing an item's priority or removing any item (a program pushes the item again and skips the stale one, as Go, Rust and Python programs do), a walk, `==` and `${h}`.

## Sorting

- **`xs->sort()` sorts in place by the item's `<`, under `T: std::Order`.** It uses the same order as `min()`, `max()`, `MinHeap` and `MaxHeap`. Natural ascending order accounts for 30 of 86 comparator lambdas in Kova's cases; natural sorts also make up about a third of Go's standard-library sorts and over half in a sample of Rust crates. The call needn't restate that order.
- **`xs->sort_by(less)` sorts in place by a different order.** `less` is a `fn(T, T) bool` that reads both items and returns whether the first must come before the second; `T` needn't implement `std::Order`. Pass a named function or an anonymous one that can read an outside table. A lambda whose body only returns `a < b` or `b > a` on its own parameters is an error with the fix `sort()`; descending order still uses a lambda. Operators aren't function values, and there is no `sorted` that copies the collection.
- **Reductions have named operations such as `sum()`, not a general `fold`.** A float `sum()` uses a fixed tree order; `fold` with addition would give a second way to sum the same values, potentially with different bits.

```rust
words->sort()
scores->sort_by(fn(a: u32, b: u32) bool { return a > b })

// Team ascending, then score descending, then name ascending.
users->sort_by(fn(a: User, b: User) bool {
    if a.team != b.team {
        return a.team < b.team
    }
    if a.score != b.score {
        return a.score > b.score
    }
    return a.name < b.name
})

// Admins first, then name.
users->sort_by(fn(a: User, b: User) bool {
    if a.is_admin != b.is_admin {
        return a.is_admin
    }
    return a.name < b.name
})
```

- **The comparator must be a strict weak ordering:** an item compared with itself gives `false`, and equivalent items give `false` both ways; use `<`, not `<=`. The compiler can't prove it. A comparator that is no order leaves every item in the list, each once, in an order the sort chooses, and the sort ends: no index the sort reads or writes depends on the comparator's answers (`tests/cases/collections/sort` runs random, always-true, `<=` and parity comparators under the sanitizers).
- **Sorting is stable:** items the comparator puts in no order keep the order they had. A sort by one key after another keeps the earlier order among equals, and the result doesn't depend on the algorithm, so a test of it is deterministic. The cost is an allocation of half the list, freed at the end, none for 32 items or fewer. It is Rust's driftsort, chosen by measurement: O(n log n) comparisons at worst, n − 1 for a list already in order.
- **The result is a boolean "comes before", not a three-way `Ordering` or an integer.** Compared on examples, the boolean versions read more directly for several criteria and for special rules, and an integer result invites subtraction, which overflows or fails for unsigned values. Neither guarantees a consistent order.

## Costs accepted

- **Sorting has two names, and descending natural order still needs a lambda.** The names distinguish the type's order from an order supplied at the call.
- **A custom sort's comparator is code the reader works through.** It shows the direction of each comparison and what breaks ties, but a comparator that isn't an order still compiles.
- **A sort allocates half the list it sorts**, the price of stability, and adds about 1,100 lines of C per item type sorted (~130 ms at gcc -O2), more in a release build for each further comparator of one item type.
- **One job, two spellings across the edge of a run:** `xs[i]` on a list, `m.at(h)` on a handle map, so a `List` swapped for a `std::HandleMap` rewrites its uses. Go pays the same, `[]` against `container/list`.
- **`m->at(k).* += 1` reads as an upsert** to readers of Go, Rust and TypeScript: `->` says the map changes, not that the key may be new. The writer's habit, `m[k] += 1`, is refused with the one-lookup count as its fix.
- **`keep_first` and `drop_first` differ by one word**, so `out->drop_first(written)` where `keep_first` was meant compiles.
- **A `List` is four words, 32 bytes, not three:** the gap before its first item, so it can be a queue. Every list pays it; a `String` doesn't. A `push` or an `insert_at(0, x)` that finds no room now and then moves every item, so both are O(1) averaged, not each time.
- **A map or a set that removes holds its holes** until they reach half its entries, and the pass that closes them is O(n).
- **Clearing a map or a set costs the room it grew to**, a step per 8 slots of its table, however few entries it holds.
- **A container created with room reserved takes two statements**, `new()` and then `reserve(n)`.
- **Equal items leave a heap in no promised order:** a schedule that must keep first in, first out among equals writes a sequence number into its item's order.
- **`into_list` names the parts `key` and `value`**, so a ranking reads `a.value > b.value` where a row struct of its own would read `a.count > b.count`.
- **A union of sets is a loop**, three lines where Python writes `a | b`.
- **`binary_search` on plain numbers writes its test in full**, `fn(y: u32) bool { return y >= x }`, where Python's `bisect_left(xs, x)` names the value.

## Alternatives considered

| Idea | Why not |
|---|---|
| Key-based sorting, as Python's `key=` or Rust's `sort_by_key`, or a `sort … by` statement | `sort_by` can read the key without a second custom sort. A statement would lack the `->` that shows the list changes in place. A key list as an argument is under Not yet |
| A comparator required for every sort, as in C's `qsort` | A common call would repeat the type's order, unlike `min()`, `max()` and heaps |
| Operator values such as `sort_by(<)`, `sort_by(>)` or `fold(+)` | A new expression form mostly saves the descending lambda, which occurs only twice in 86 sort lambdas in Kova's cases. It would make it just as easy to pass `<=`, which isn't an order for sorting |
| Named `order::ascending` and `order::descending` comparators | A module for two functions, when `sort()` covers the common case and a descending lambda says the order directly |
| A three-way `Ordering` or an integer comparator result, as Rust's `cmp` or C's `qsort` | The boolean "comes before" read more directly in compared examples; an integer result invites subtraction, which overflows |
| A capacity constructor, Rust's `with_capacity(n)` or `List.new(n)` | Two constructors where one is the other with an argument fixed; a bare number reads as a length, as in C++'s `vector<int>(16)` |
| C++'s `reserve(n)`, room for `n` in all | Where it meant more, a silent no-op; every caller knows what it is about to add |
| `xs->resize(n, x)` to fill a list, as C++ and Rust | A second way to add items |
| `List<T>.from(items)` or `append(items)` cloning each item, as C++'s `initializer_list`, Rust's `extend_from_slice` and Go's `append` | A literal of owners would be built only to be cloned and dropped, a type with no `clone` couldn't go in, and a writer who expected a move gets a silent deep copy |
| An array literal that becomes a `List` where one is expected, as Swift's `ExpressibleByArrayLiteral` | Whether `f([1, 2])` borrows an array or allocates a list would depend on `f`'s signature. Adding it later breaks nothing |
| `push_str`, as Rust's, to append a `String` to a byte list | A function for `List<u8>` alone, which a generic type can't attach; `append` takes the bytes |
| `std::Deque<T>`, a ring beside `List`, as Rust's `VecDeque` | A ring is no one run: no slice, so `d.at(i)` beside `xs[i]`, and `sort` or `index_of` written again or missing; a list made a queue rewrites every use |
| `insert(i, x)` and `remove(i)`, as Rust's | A reader took `remove(3)` for removing the value 3, which compiles on a list of numbers |
| `truncate(n)`, as Rust's | A reader couldn't tell whether `n` stays or goes; it names no end and has no partner for the front |
| A list given a slice of itself, `xs = xs[a..<b]`, as Go's reslice | A view on the right of `=` where an owner goes; the meaning would turn on both sides naming one place, and readers of Python, TypeScript and Rust read a new list |
| `filter(test)` in place | Elsewhere it returns a new collection and leaves this one |
| `xs.last()`, as Rust's | Optional in Rust, a throw in Kotlin and Java's `getLast()`: the name doesn't say which, where `get_last` does |
| A negative index counting from the end, Python's `xs[-1]` or TypeScript's `at(-1)` | Two exceptions to `-` on unsigned indexes; `xs[-i - 1]` reads one way in Python and another here; `at(i - 1)` at `i == 0` would silently give the last item |
| `lower_bound(x)` and `upper_bound(x)`, or `binary_search(x)` giving found or insert-here, as Rust's `Result<usize, usize>` | Two functions, or a value and a test, where a test says `>=` or `>` on the line; a list of records sorted by a field needs a test anyway |
| One writable lookup, `m->at(k)`, alone | Reads in a read-only function wouldn't compile without `mut` on the receiver, which spreads to every caller |
| `get` and `get_mut`, as Rust's | `_mut` says what `->` says, and two bodies may drift |
| A qualifier that makes mutability generic, as D's `inout`, or every function returning a view callable with `->` | A writable result is the API's choice, as a sorted tree's key shows, and an edit to a body could take `->` from callers; the mark names the one thing that changes |
| `m[k]` on a map or a handle map, as most languages | `[]` takes a position in a run; a key is no position |
| `for k, v in m`, as Go and Python | A bare `for` walks a run, and two names are a position and an item; a named walk serves `std`'s and a program's containers alike |
| A map literal, `["ann": 31, "bo": 2]` | Its commonest job, a fixed table, is a `match` on the key, which allocates and hashes nothing |
| An insert-or-get lookup, as Kotlin's `getOrPut` or Rust's `entry().or_insert()` | Shorthand that removes no mistake: the count above is one lookup and right |
| No order promised, randomised, as Go's maps | Output would differ between runs, and failures would not repeat; the list of entries gives an order for nothing |
| A walk whose order a removal changes, as Zig's `swapRemove` and `indexmap`'s `swap_remove` | An exception a reader works out entry by entry; a document edited and written back moves a field |
| An unseeded hash, as Zig's default, with a seeded map a program asks for | A map whose keys come from outside is open to keys chosen to collide unless its writer remembers |
| A seed per map, as Rust's `RandomState` | One more word per map for no gain: one per process already defends every map |
| `s->add(x)` giving whether `x` was new, or `remove` giving whether it was held, as Rust's `insert` and `remove` | A second job for each verb; `contains` before `add` says it, and `remove(x) != null` is the `bool` while handing back the item |
| `union`, `intersection`, `difference` and `is_subset` as new sets, as Python's | Each new set clones every item where the line shows none; `keep_where` does the two that remove, in place. Adding them later breaks nothing |
| `remove(h) ?T` on a handle map, as a map's `remove` | A double remove would pass silently, since a result can be ignored; code that expects absence tests `contains(h)` |
| The names `SlotMap`, `Slab`, `Arena` or `Pool` | `SlotMap` names how it is built and its key isn't a handle; `Arena` and `Slab` are allocator words; a pool means reusable resources, as Go's `sync.Pool` |
| One heap type made with a direction, as `PriorityQueue.smallest_first()` or `Heap.new(order)` | The direction shows only where the heap is made; a field or a parameter reads `Heap<Timer>` |
| A heap ordered by a stored comparator, as C++'s `priority_queue` | A second way to order one; an order that reads an outside table can't be stored, so the item carries its key |

### Not yet

- **A sort by a list of keys as an argument**, `users->sort_by(by u: u.team then u.score descending then u.name)`, which the compiler turns into the comparator and in which no non-order can be written. It needs words of its own, and most sorts have one key; a second way to write a comparator.
- **An unstable sort in place**, as Rust's `sort_unstable`, under a name that says so, where a benchmark shows the allocation matters.
- **`dedup`, `swap_remove`, `rotate`, `fill`** on a list, and a run searched inside a `[]u8`, a last position on a `[]T`, `count`: when a common kind of program needs them.
- **`xs.get_from_end(k)`**, counting from 1 so that `get_from_end(0)` is a compile error: a length check and `xs[xs.len() - k]` do it, as in Go.

## Open questions

### Deferred until a program needs it

304. **A sorted map and set.** Range and prefix scans, the nearest key at or before a value, and the smallest and largest key, each O(log n) while keys come and go: a database's index, an order book, timers that are cancelled. Reopens when programs of a common kind need those on data that changes faster than a sorted `List` with `binary_search` and `insert_at` keeps up. Then: `std::SortedMap<K: std::Order, V>` and `std::SortedSet<T: std::Order>`, a B-tree, with `Map`'s functions, `entries_from(key)`, descending walks, `get_first`/`get_last`, `pop_first`/`pop_last`, `get_at_or_before`/`get_at_or_after`, and a NaN key panicking as a heap's does. The name says what the reader relies on, as `HandleMap` does over `SlotMap`.
