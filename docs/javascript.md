---
id: javascript
title: Functions for JavaScript
section: language
summary: export js fn, what crosses between Kova and a web page, handles, thrown errors, promises, locks, and names
aliases: [js, browser, page, web, wasm, typescript, promise, es module, export js]
---

# Functions for JavaScript

- [Exports](#exports): Declare what a page calls.
- [What Crosses](#what-crosses): Which Kova type is what in JavaScript.
- [Waiting](#waiting): `io` makes a call a `Promise`; a `lock` needs it.
- [Names](#names): Which names are taken.

A web page calls Kova through `export js fn`. `kova check` reads and checks these functions today, on every target the package lists; `kova build` doesn't write the JavaScript module yet, and says so (`not-built`). A package for a page has `targets = ["browser-wasm"]` in `kova.toml`.

## Exports

```kova
import std

struct Index {
    titles: List<String>,
}

enum LoadError implements std::Error {
    Empty,
}

export js fn new_index() Index {
    return Index{ titles: List<String>.new() }
}

export js fn add(index: mut Index, title: own String) {
    index.titles->push(own title)
}

export js fn search(index: Index, query: String, limit: usize) List<u32> {
    var hits = List<u32>.new()
    for i, title in index.titles {
        if hits.len() < limit && title.contains(query) {
            hits->push(u32(i))
        }
    }
    return hits
}

export js fn load(text: String, io: std::Io) Index!LoadError {
    if text == "" {
        return LoadError.Empty
    }
    return Index{ titles: List<String>.from([text.clone()]) }
}
```

The page will write:

```js
import { instantiate } from "./notes/app.js";

const notes = await instantiate();
const index = notes.new_index();
notes.add(index, "raylib");
const hits = notes.search(index, "ray", 20);     // a Uint32Array
const loaded = await notes.load("text", signal); // it takes io: a Promise, and an AbortSignal if you like
index.free();
```

- An `export js fn` is a free function in any module of the package (the `attach` rule doesn't apply). Kova code and tests call it as any other. It needs no `pub`; `pub export js fn` is for other Kova code too.
- `export js` goes on functions only. A struct needs no mark. For a constant, write an `export js fn` that returns it.
- There is no `js fn` without `export`: JavaScript gets no pointer to a Kova function, and Kova takes no function from JavaScript. Return what a callback would be given.
- One declaration serves one side. For C and JavaScript both, write a plain `fn` and have an `export c fn` and an `export js fn` call it.
- One that calls C takes a `#c(…)` mark as any function does ([c-abi.md](c-abi.md)).
- A package has a `main` or `export js fn`s, not both (`export-place`); a program in `cmd/` is separate. A `.test.kova` file exports nothing, and a dependency's `export js fn`s aren't part of your module.

## What Crosses

| Kova | JavaScript |
|---|---|
| `i8` to `i32`, `u8` to `u32`, `isize`, `usize`, `f32`, `f64` | `number` |
| `i64`, `u64` | `bigint` |
| `bool` | `boolean` |
| `String` | `string`, copied |
| parameter `[]u8`, result `List<u8>` | `Uint8Array`, copied |
| the same of another number, as `[]f32` | its array, as `Float32Array`, copied: `BigInt64Array` and `BigUint64Array` for 64 bits, `Int32Array` and `Uint32Array` for `isize` and `usize` |
| parameter `[]String`, result `List<String>` | `string[]`, copied |
| your struct, or a dependency's | an object of a class with the struct's name |
| `?T` of any of these | `T \| null` |
| result `T!E` | `T`; an error is thrown |
| last parameter `io: std::Io` | a `Promise` of the result, and an optional `AbortSignal` as the last argument |

Everything else is `export-type`, with what to write: enums, interfaces, `Map`, lists of structs, types of `std`, generic types, C's types, functions and `[N]T`. Hold such a value in a field of a struct, and give JavaScript that struct.

- **A struct is a handle.** JavaScript can't see its fields, and calls `free()` on it when done. `x: T` borrows it, `x: mut T` borrows it to change, and with `x: own T` JavaScript gives it up and can't use it again. A returned struct is a new object.
- **A copy is changed by returning it.** `mut` on anything but a struct is an error: take `pixels: own List<u8>`, change it and return it. `own String` and `own List<T>` keep the copy without making a second.
- **No view is returned**, so nothing `in` a parameter: return a copy.

```kova error[export-type]
export js fn darken(pixels: mut []u8) {
    for p in mut pixels {
        p.* /= 2
    }
}
```

## Waiting

A function without `io` is an ordinary call in JavaScript, and can't wait. So one that gets to a `lock`, in its own body or through any function it calls, one kept in a field too, is `export-wait`: a task that waits inside its own `lock` would hold it up. The fix is `io: std::Io` as the last parameter, which makes it a `Promise`. Locks inside `std`, as a regular expression has, don't count: nothing waits in them.

```kova error[export-wait]
import std

struct Game {
    best: std::Mutex<u32>,
}

export js fn best(game: Game) u32 {
    lock game.best {
        return game.best
    }
}
```

## Names

- JavaScript calls a function by its name as written: `new_index`, not `newIndex`.
- An export is a method of what `instantiate()` gives, so a word JavaScript reserves is fine: `notes.delete(id)`.
- `main`, `then`, `constructor`, `__proto__`, `instantiate`, `free` and `memory` are taken (`export-name`).
- Two `export js fn`s of one name in a package are an error, whatever their modules, and so are two structs of one name that JavaScript gets objects of. So is a struct called `Promise`, `Error`, `AbortSignal` or as one of the number arrays.
