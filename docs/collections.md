---
id: collections
title: Collections
section: recipes
summary: Sorting, binary search, filtering, and the methods of slices, List, Map, Set, HandleMap and the heaps
aliases: [array, slice, list, vec, vector, stack, queue, deque, sort, sorting, sort_by, binary_search, bisect, lower_bound, partition_point, filter, retain, reverse, swap, map, hashmap, dict, set, hashset, handlemap, slotmap, heap, priority queue]
---

# Collections

- [Sorting](#sorting): Sort in place with `xs->sort()` or `xs->sort_by(less)`.
- [Binary Search](#binary-search): Search a sorted slice or find a boundary.
- [Filtering](#filtering): Keep matching items in place or build a new collection.
- [Lists](#lists): Use `List<T>` for growable items, stacks and queues.
- [Maps](#maps): Use `Map<K, V>` for insertion-ordered lookups, not `m[k]`.
- [Sets](#sets): Use `Set<T>` for membership and set operations.
- [Handle Maps](#handle-maps): Keep stable handles to items in `std::HandleMap<T>`.
- [Heaps](#heaps): Take the next priority item from a min or max heap.

`List<T>`, `Map<K, V>` and `Set<T>` are built in; `std::HandleMap<T>`, `std::MinHeap<T>` and `std::MaxHeap<T>` need `import std`. A `List<T>` or `[N]T` is borrowed as a `[]T` wherever one is expected, so slice methods work on all three (`kova doc types#arrays-and-slices`).

Every container has `T.new()` (allocates nothing), `->reserve(n)` (room for `n` more), `->clear()` (drops the items, keeps the room) and `.len()`. No capacity constructor, no `is_empty`: write `xs.len() == 0`. An empty `List`, `Map` or `Set` is a constant: a struct field's default, `entries: List<Entry> = List<Entry>.new(),`, or a `const`'s value; each use is a new empty container (`kova doc types#structs`). An empty `[]` where one is wanted is `type-mismatch`, fixed to `.new()`.

## Sorting

- `xs->sort()` sorts a list, an array or a part of one (`xs[2..]->sort()`) in place by the item's `<`. The item type must implement `std::Order`, as for `min()`, `max()` and heaps.
- `xs->sort_by(less)` takes a named or anonymous `fn(T, T) bool` for a different order; the item type need not implement `std::Order`. Return `true` when the first item goes before the second. Use a strict weak order (`<`, not `<=`; a float key that can be NaN isn't one). If the anonymous function only compares its two parameters in their natural ascending order, use `xs->sort()` instead.
- Both sorts are stable: items that compare as equivalent keep their relative order. For a sorted copy, clone the run, then sort the copy.

```kova
pub struct Player {
    pub name: String,
    pub score: u32,
}

pub fn rank(players: mut List<Player>) {
    players->sort_by(fn(a: Player, b: Player) bool {
        if a.score != b.score {
            return a.score > b.score
        }
        return a.name < b.name
    })
}
```

## Binary Search

`xs.binary_search(passes) usize` returns the first index whose item passes, or `xs.len()` if none does. The items must fail `passes` for a prefix and pass it for the rest, as in a list sorted by what the test reads. `>=` gives the lower bound, `>` the upper bound.

```kova
pub fn insert_sorted(xs: mut List<u32>, x: u32) {
    let at: usize = xs.binary_search(fn(y: u32) bool {
        return y >= x
    })
    xs->insert_at(at, x)
}
```

For repeated searches, measure with your actual keys: release builds can choose the next bounds without branching, which helps with random keys but can cost time when keys arrive in order or almost always land in the first slot.

## Filtering

`->keep_where(keep)` keeps the items `keep` passes, in place, in order, on `List`, `Map`, `Set` and `std::HandleMap`; a map's test takes a `std::MapEntry<K, V>`. No `filter` returning a new container: `.clone()` first. "Any item passes" is `xs.index_where(test) != null`.

```kova
import std

pub fn drop_expired(sessions: mut Map<String, u64>, now: u64) {
    sessions->keep_where(fn(e: std::MapEntry<String, u64>) bool {
        return e.value > now
    })
}
```

## Lists

Use `List<u8>` for binary data and writable byte buffers. To build text, start with `var out = ""` and use `out->append(text)` on the `String` (`kova doc strings`).

`List<T>` is also the stack and the queue: `->pop()` takes from the end and `->pop_first()` from the front, both O(1), so a work queue is `for let x = queue->pop_first() { ... }`.

Methods: `List<T>.new()`, `.from(own items)`, `.filled(n, x)` (`n` clones), `->push(own x)`, `->append(own items)` (takes a whole array or list, but copies a borrowed slice of plain data; a `String` supplies a read-only `[]u8`), `->pop() ?T`, `->pop_first() ?T`, `->insert_at(i, own x)`, `->remove_at(i) T`, `->keep_first(n)`, `->drop_first(n)`.

| Slice method or expression | Does |
|---|---|
| `xs[i]`, `xs[a..<b]`, `xs.len()` | Item (panics out of range), sub-slice view, length |
| `.get(i) ?T`, `.get_last() ?T` | Item or null; no `first()`: write `xs.get(0)` |
| `.contains(x)`, `.index_of(x) ?usize`, `.index_where(test) ?usize` | Equal item (`T: std::Equality`); first item that passes |
| `.starts_with(run)`, `.ends_with(run)` | Compare a prefix or suffix; an empty run panics |
| `.min() ?T`, `.max() ?T`, `.sum() T` | `min`/`max` need `std::Order` and give null when empty; `sum` needs `std::Number` and gives 0 when empty |
| `.join(sep) String` | Each item's `${}` text with `sep` between |
| `.clone() List<T>` | An owned copy. An owning `[N]T` clones to `[N]T`; a plain-data array is just copied |
| `->sort()`, `->sort_by(less)`, `->reverse()`, `->swap(i, j)` | Change the items in place |

`==` compares items in order. Walk backwards with `for x in xs.reversed()` (`kova doc control-flow#loops`).

## Maps

`Map<K, V>` is a hash map; keys need `std::Hash` and `std::Equality`. Walks and `${m}` follow insertion order, also after removals. No `m[k]`: name the lookup. `==` holds for the same keys with equal values, any order.

```kova
pub fn count_words(text: String) Map<String, u32> {
    var counts = Map<String, u32>.new()
    for word in text.words() {
        let n: ?mut u32 = mut counts->get(word)
        if n == null {
            counts->put(word.clone(), 1)
        } else {
            n.* += 1
        }
    }
    return counts
}
```

Methods: `->put(own k, own v)` (insert or replace; the only insert), `.get(k) ?V` / `->get(k) ?mut V` (null when missing), `.at(k)` / `->at(k)` (panics when missing: `m->at(k).n += 1`), `->remove(k) ?V`, `.contains(k)`, `for e in m.entries()` (`e.key`, `e.value`), `for v in m.values()`, `for v in mut m->values()` (`v.* += 1`), `(own m).into_list() List<std::MapEntry<K, V>>` (e.g. to sort).

`(own m).into_list()` hands over the entry list without cloning keys or values. It packs the list in place first if there are holes left by removals.

Hashing uses one seed per process, from the system; each test hashes with its own seed (`kova doc tests#seeds`). A map still iterates in insertion order, not hash order.

## Sets

`Set<T>` is a map's keys alone: same hashing, same insertion order. No `union` or `intersection`: intersect with `keep_where`, unite with a loop of `add`.

```kova
pub fn keep_shared(tags: mut Set<String>, other: Set<String>) {
    tags->keep_where(fn(x: String) bool {
        return other.contains(x)
    })
}
```

Methods: `Set<T>.from(own items)`, `->add(own x)` (an item already held stays, the new one is dropped), `.contains(x)`, `->remove(x) ?T`, `for x in s.items()`, `(own s).into_list() List<T>`.

## Handle Maps

`std::HandleMap<T>` owns values and hands out `std::Handle<T>` keys: plain data with `std::Hash` and `std::Equality`, so handles go in lists, sets and map keys. For graphs: `kova doc ownership#handle-maps`.

```kova
import std

pub struct Node {
    pub edges: List<std::Handle<Node>>,
}

pub fn visit(g: std::HandleMap<Node>, h: std::Handle<Node>, seen: mut Set<std::Handle<Node>>) {
    if seen.contains(h) {
        return
    }
    seen->add(h)
    for next in g.at(h).edges {
        visit(g, next, mut seen)
    }
}
```

Methods: `->add(own x) Handle<T>`, `.at(h)` / `->at(h)`, `.get(h) ?T` / `->get(h) ?mut T`, `->remove(h) T`, `.contains(h)`, `for e in m.entries()` (`e.handle`, `e.value`), `for v in mut m->values()`, `->keep_where(keep)` (test takes a `std::HandleEntry<T>`).

## Heaps

`std::MinHeap<T>` pops the smallest item first, `std::MaxHeap<T>` the largest, by `T`'s `std::Order`. The order can't be passed in: put the key in the item and declare its `<`. Equal items come out in no promised order. Pushing a float NaN panics.

```kova
import std

pub struct Job implements std::Order {
    pub due: u64,
    pub name: String,
}

fn (a: Job) < (b: Job) bool {
    return a.due < b.due
}

pub fn run_in_order(jobs: mut std::MinHeap<Job>, done: mut List<String>) {
    for let job = jobs->pop() {
        done->push(own job.name)
    }
}
```

Methods: `->push(own x)`, `->append(own items)`, `->pop() ?T`, `.peek() ?T` (the next `pop`, left in place). No walk, no `==`, no priority change: push the item again and skip the stale one when it comes out.
