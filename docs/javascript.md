---
id: javascript
title: Functions for JavaScript
section: language
summary: export js fn, what crosses between Kova and a web page, handles, thrown errors, promises, locks, and names
aliases: [js, browser, page, web, wasm, typescript, promise, es module, export js]
---

# Functions for JavaScript

- [Exports](#exports): Declare what a page calls.
- [The Module](#the-module): What `kova build` writes, and how a page loads it.
- [What Crosses](#what-crosses): Which Kova type is what in JavaScript.
- [Objects](#objects): `free()`, and which uses are refused.
- [Errors and Panics](#errors-and-panics): What a call throws.
- [Waiting](#waiting): `io` makes a call a `Promise`; a `lock` needs it.
- [Names](#names): Which names are taken.

A web page calls Kova through `export js fn`. `kova check` reads and checks these functions today, on every target the package lists. `kova build --target=browser-wasm` isn't open yet, and says so: what it writes is described here as it will be. A package for a page has `targets = ["browser-wasm"]` in `kova.toml`.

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

JavaScript calls them:

```js
import { instantiate } from "./notes/app.js";

const notes = await instantiate();
const index = notes.new_index();
notes.add(index, "raylib");
const hits = notes.search(index, "ray", 20);     // a Uint32Array
const loaded = await notes.load("text", signal); // it takes io: a Promise, and an AbortSignal if you like
loaded.free();
index.free();
```

- An `export js fn` is a free function in any module of the package (the `attach` rule doesn't apply). Kova code and tests call it as any other. It needs no `pub`; `pub export js fn` is for other Kova code too.
- `export js` goes on functions only. A struct needs no mark. For a constant, write an `export js fn` that returns it.
- There is no `js fn` without `export`: JavaScript gets no pointer to a Kova function, and Kova takes no function from JavaScript. Return what a callback would be given.
- One declaration serves one side. For C and JavaScript both, write a plain `fn` and have an `export c fn` and an `export js fn` call it.
- One that calls C takes a `#c(…)` mark as any function does ([c-abi.md](c-abi.md)).
- A package has a `main` or `export js fn`s, not both (`export-place`); a program in `cmd/` is separate. A `.test.kova` file exports nothing, and a dependency's `export js fn`s aren't part of your module.

## The Module

`kova build --release` writes three files into `kova-out/browser-wasm/release/`, or into `--out-dir=DIR`:

| File | What it is |
|---|---|
| `app.js` | the ES module that the page imports |
| `app.d.ts` | its types for TypeScript (5.7 or later), with your comments above the functions and structs |
| `app.wasm` | the compiled code, which `app.js` loads from beside itself |

- **`instantiate()` is all there is to load:** it returns a promise of an object with your functions. The code is loaded once. Each further call gives a program of its own, with its own memory.
- Keep the three files together. Vite and other bundlers find `app.wasm` by themselves, with no plugin. A page without a bundler needs a server that sends `app.wasm`, as every page with modules needs one; the type `application/wasm` lets the browser compile while it loads.
- A page with a `Content-Security-Policy` allows any WebAssembly, and so this module, by `script-src 'self' 'wasm-unsafe-eval'`.
- It works the same in a page, in a worker (`new Worker(url, { type: "module" })`) and in Node.
- A development build is larger and slower to load: a panic then shows its calls, and an object that is never freed gives a warning.
- `debug_print` writes to the console.
- A function that takes `io` is `not-built`, and so is a library with C of its own.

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

- **A struct is a handle:** an object whose fields JavaScript can't see ([Objects](#objects)). `x: T` borrows it, `x: mut T` borrows it to change, and with `x: own T` JavaScript gives it up and can't use it again. A returned struct is a new object.
- **A copy is changed by returning it.** `mut` on anything but a struct is an error: take `pixels: own List<u8>`, change it and return it. `own String` and `own List<T>` keep the copy without making a second.
- **No view is returned**, so nothing `in` a parameter: return a copy.

```kova error[export-type]
export js fn darken(pixels: mut []u8) {
    for p in mut pixels {
        p.* /= 2
    }
}
```

- **Arguments are checked before anything else happens.** One of the wrong type, or a number that doesn't fit, throws a `TypeError` that names the parameter, and no other argument is taken. For `?T`, `undefined` is `null`.
- A string with half of a surrogate pair gets U+FFFD in its place, as everywhere in the browser.

## Objects

JavaScript doesn't free your struct: whoever holds the object calls `free()`, or declares it with `using` where the browser has that. An object that is dropped without it keeps its memory for as long as the page lives.

- `free()` twice does nothing.
- Any other use after `free()`, or after a function took the object with `own`, throws a `TypeError`.
- One object can't be two arguments of a call that changes or keeps either.
- An object of one `instantiate()` can't go to a function of another.
- A proxy of an object isn't the object, and is refused. Keep objects out of state that a framework wraps: in Vue, `markRaw(index)`.

## Errors and Panics

- **An error is thrown:** an `Error` whose `name` is the error type's and whose `message` is its text.
- **A panic ends the program that `instantiate()` gave.** It is printed to the console and thrown as an `Error` with the name `Panic`. Its data may be half changed, so every later call throws too. Call `instantiate()` again for a new one.

```js
try {
    show(notes.load_all(text));
} catch (error) {
    if (error.name !== "LoadError") throw error;
    show_message(error.message);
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
- Two `export js fn`s of one name in a package are an error, whatever their modules, and so are two structs of one name that JavaScript gets objects of. So is a struct called `Promise`, `Error`, `AbortSignal`, `ArrayBuffer`, `Symbol`, `Library` or as one of the number arrays.
