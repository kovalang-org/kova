---
id: javascript
title: JavaScript
section: language
summary: export js fn for a page to call, std::browser for a page's elements, js.js for Kova to call JavaScript, what crosses between Kova and a web page, handles, thrown errors, promises, locks, and names
aliases: [js, browser, dom, element, localstorage, page, web, wasm, typescript, promise, es module, export js, import js, js.js, jsdoc]
---

# JavaScript

- [Exports](#exports): Declare what a page calls.
- [The Module](#the-module): What `kova build` writes, and how a page loads it.
- [What Crosses](#what-crosses): Which Kova type is what in JavaScript.
- [Objects](#objects): `free()`, and which uses are refused.
- [Errors and Panics](#errors-and-panics): What a call throws.
- [Waiting](#waiting): `io` makes a call a `Promise`; a `lock` needs it.
- [Names](#names): Which names are taken.
- [The Page](#the-page): `std::browser`: elements, the address, text that the browser keeps.
- [Events](#events): Listeners, messages, timers and the loop that reads them.
- [Fetching](#fetching): Requests, JSON and streamed responses.
- [Calling JavaScript](#calling-javascript): `js.js`, its JSDoc types, and `import js`.
- [Promises and Streams](#promises-and-streams): Calls that wait, time limits, `AbortSignal`, and `js::Stream`.
- [Types of js.js](#types-of-jsjs): Which JSDoc type is what in Kova.
- [What Is Read](#what-is-read): The forms of a function that Kova can call.
- [Where It Runs](#where-it-runs): What a build writes, and what a test does.

A web page calls Kova through `export js fn`, and Kova calls JavaScript through [`js.js`](#calling-javascript). `kova check` checks both. [Build for a browser](platforms.md) with `kova build --target=browser-wasm`. A package for a page has `targets = ["browser-wasm"]` in `kova.toml`.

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
        if hits.len() == limit {
            break
        }
        if query == "" || title.contains(query) {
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
const hits = notes.search(index, "ray", 20); // a Uint32Array
const signal = AbortSignal.timeout(5000);
const loaded = await notes.load("text", { signal }); // stop after five seconds
loaded.free();
index.free();
```

- An `export js fn` is a free function in any module of the package (the `attach` rule doesn't apply). Kova code and tests call it as any other. It needs no `pub`; `pub export js fn` is for other Kova code too.
- `export js` goes on functions only. A struct needs no mark. For a constant, write an `export js fn` that returns it.
- There is no `js fn` without `export`: JavaScript gets no pointer to a Kova function, and Kova takes no function from JavaScript. Return what a callback would be given.
- One declaration serves one side. For C and JavaScript both, write a plain `fn` and have an `export c fn` and an `export js fn` call it.
- One that calls C takes a `#c(…)` mark as any function does ([c-abi.md](c-abi.md)).
- A root `main` rules out `export js fn`s (`export-place`); a program in `cmd/` is separate. A `.test.kova` file exports nothing, and a dependency's `export js fn`s aren't part of your module.

## The Module

For `browser-wasm`, `kova build --release` writes three files into `kova-out/browser-wasm/release/`, or into `--out-dir=DIR`:

| File | What it is |
|---|---|
| `app.js` | the ES module that the page imports |
| `app.d.ts` | its types for TypeScript (5.7 or later), with your comments above the functions and structs |
| `app.wasm` | the compiled code, which `app.js` loads from beside itself |

- **`instantiate()` is all there is to load:** it returns a promise of an object with your functions. The code is loaded once. Each further call gives a program of its own, with its own memory.
- Keep the three files together. Vite and other bundlers find `app.wasm` by themselves, with no plugin. A page without a bundler needs a server that sends `app.wasm`, as every page with modules needs one; the type `application/wasm` lets the browser compile while it loads.
- To allow this module and WebAssembly in a page’s `Content-Security-Policy`, use `script-src 'self' 'wasm-unsafe-eval'`.
- A library that needs no page APIs can also run in a worker (`new Worker(url, { type: "module" })`) or Node. See [Waiting](#waiting) for host requirements.
- A development build is larger and slower to load: a panic then shows its calls, and an object that is never freed gives a warning.
- `debug_print` writes to the console.
- A library with C of its own is `not-built`.

## What Crosses

| Kova | JavaScript |
|---|---|
| `i8` to `i32`, `u8` to `u32`, `isize`, `usize`, `f32`, `f64` | `number` |
| `i64`, `u64` | `bigint` |
| `bool` | `boolean` |
| `String` | `string`, copied |
| parameter `[]u8`, result `List<u8>` | `Uint8Array`, copied |
| the same of another number above, as `[]f32` | its array, as `Float32Array`, copied: `BigInt64Array` and `BigUint64Array` for 64 bits, `Int32Array` and `Uint32Array` for `isize` and `usize` |
| parameter `[]String`, result `List<String>` | `string[]`, copied |
| your struct, or a dependency's | an object of a class with the struct's name |
| `?T` of any of these | `T \| null` |
| result `T!E` | `T`; an error is thrown |
| last parameter `io: std::Io` | a `Promise` of the result, and an optional last argument `options?: { signal?: AbortSignal }` |

`u128`, `i128`, `u256` and `i256` don't cross directly, even as `bigint`. To exchange their values, use decimal [strings](types.md#conversions).

Everything else is `export-type`, with what to write: enums, interfaces, `Map`, lists of structs, types of `std`, generic types, C's types, functions and `[N]T`. Hold such a value in a field of a struct, and give JavaScript that struct.

- **A struct is a handle:** an object whose fields JavaScript can't see ([Objects](#objects)). `x: T` borrows it, `x: mut T` borrows it to change, and with `x: own T` JavaScript gives it up and can't use it again. Even a struct with just a number works this way. A returned struct is a new object.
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
    const loaded = await notes.load(text);
    try {
        show(notes.search(loaded, "ray", 20));
    } finally {
        loaded.free();
    }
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

With `io` last, the call is a `Promise`, and the function waits as any Kova code does: it sleeps, opens a `taskgroup`, receives from a channel, holds a `lock`. The page goes on meanwhile, and several calls run at once, by turns on the page's one thread.

```kova
import std
import std::time

struct Job {
    done: u32 = 0,
}

export js fn new_job() Job {
    return Job{ .. }
}

export js fn run(job: mut Job, steps: u32, io: std::Io) u32!std::IoError {
    for _ in 0..<steps {
        try time::sleep(100ms, io)
        job.done += 1
    }
    return job.done
}
```

```js
const job = jobs.new_job();
const control = new AbortController();
stop_button.onclick = () => control.abort();
try {
    show(await jobs.run(job, 50, { signal: control.signal }));
} catch (error) {
    if (error.name !== "AbortError") throw error;
} finally {
    job.free();
}
```

- **Whatever goes wrong rejects the promise:** a wrong argument, an error, a panic. Nothing is thrown by the call itself.
- **To stop a call, pass `{ signal }` last, as with `fetch`.** You can leave out the options, but not a preceding `?T`: pass `null` if it has no value. One signal can stop several calls. If it has already aborted, the function never starts and takes nothing.
- **An abort stops the function's `io`** just like a `std::Stop`: waits end with `Cancelled` and `io.cancelled()` returns `true`. A long computation should check `io.cancelled()` now and then to give the page a turn.
- **After an abort, the promise rejects once the function ends**, whatever it returned. It rejects with the signal's reason: `abort()` gives an `AbortError`, and `abort(reason)` gives `reason`.
- **An object is borrowed until the promise settles.** A call that borrows it (`x: T`) shares it with other calls that only borrow it, and one that takes `x: mut T` has it alone. Any other use, `free()` included, throws a `TypeError` that names the call to `await`.
- **A panic ends every call that waits,** and rejects each promise with the same `Panic`. Later calls are rejected too.
- Up to 1,000 calls run at once, fewer if they start tasks of their own, and the next ones start as others end. So a call that waits for a later one can wait for ever once so many run.
- During a call, JavaScript that Kova called, as from `js.js`, can't call the library. It may abort a signal.
- These functions need a browser that can suspend WebAssembly: Chrome 137, Firefox 153, Safari 27 or later (Node 24 needs `--experimental-wasm-jspi`). In an older one they reject with an error that says so, and the functions without `io` work.

## Names

- JavaScript calls a function by its name as written: `new_index`, not `newIndex`.
- An export is a method of what `instantiate()` gives, so a word JavaScript reserves is fine: `notes.delete(id)`. Arguments go by position. `app.d.ts` keeps parameter names as written where TypeScript allows, as `await`. A name it can't use gets an `_`, as `class_` for `class`.
- `main`, `then`, `constructor`, `__proto__`, `instantiate`, `free` and `memory` are taken (`export-name`).
- Two `export js fn`s of one name in a package are an error, whatever their modules, and so are two structs of one name that JavaScript gets objects of. So is a struct called `Promise`, `Error`, `AbortSignal`, `ArrayBuffer`, `Symbol`, `Library` or as one of the number arrays.

## The Page

`std::browser` reads and changes the page a program runs in, with no JavaScript of your own:

```kova
import std
import std::browser

fn main(io: std::Io) {
    let list: browser::Element = browser::at("#notes", io)
    let text: String = browser::stored("notes", io) ?? "raylib"
    for note in text.split("\n") {
        let item: browser::Element = browser::create("li", io)
        item.set_text(note, io)
        item.set_class("long", note.len() > 40, io)
        list.append(item, io)
    }
}
```

- **`at` panics if nothing matches, `find` gives null.** Both take a CSS selector, for the whole page or inside an element. `kova doc std::browser` lists all functions.
- **An element is a handle.** `clone()` gives a second one to the same element. Dropping a handle leaves the page as it is; `remove` takes the element out.
- Read a form control with `el.value(io)` or `el.checked(io)`. `el.set_value(text, io)` and `el.set_checked(on, io)` skip unchanged values, so setting the same text preserves the selection.
- `el.attribute(name, io)` reads an attribute; `el.remove_attribute(name, io)` removes it. For CSS use `el.set_style(property, value, io)` (`""` removes the setting). Move a child with `el.insert_before(child, before, io)` and bring it into view with `child.scroll_into_view(io)`.
- **Text is never code.** `set_text` shows `<b>` as it is written, and there is no `innerHTML`. `set_attribute` panics on `onclick` and the like and on `srcdoc`, and an address that begins with `javascript:` becomes `about:blank`. A `<script>` or `<base>` can't be made or changed.
- **`store` gives whether the browser kept the text,** and null removes it. `go` shows another address of the same site without loading it, and gives false for one of another site.
- [Events](#events) go to the loop that owns the page’s state.
- It is for a page alone: for another target `import std::browser` is an error (`target-lacks`), and so is a call that leads to it through a dependency.

What isn't there, as the size of an element or a canvas, is a function of `js.js` that takes the element.

## Events

One loop owns the state. A listener puts a message in its queue; it doesn't call the loop, even when a call such as `focus` fires the event.

```kova
import std
import std::browser

enum Message {
    Add,
    Delete {
        index: usize,
    },
}

fn main(io: std::Io) {
    let events = browser::Events<Message>.new()
    let form: browser::Element = browser::at("form", io)
    let list: browser::Element = browser::at("ul", io)
    events.on_with(form, "submit", browser::Listen{ instead: true, .. }, Message.Add, io)
    var items = List<String>.new()
    var rows: browser::Events<Message> = events.view()
    for let hit = events.next(io) {
        match hit.message {
            Message.Add => items->push(form.at("input", io).value(io))
            Message.Delete => items->remove_at(hit.message.index)
        }
        list.clear(io)
        // The listeners of the old rows end here.
        rows = events.view()
        for i, item in items {
            let row: browser::Element = browser::create("li", io)
            row.set_text(item, io)
            rows.on(row, "click", Message.Delete{ index: i }, io)
            list.append(row, io)
        }
    }
}
```

- **`hit.message` is a copy of what you registered.** To tell which row was clicked, put its id in the message. `hit.event` is a snapshot: `value`, `checked`, `key`, `x`, `y` and the other fields are as they were when the event fired, not when you read it.
- **Register on `events` for the life of the loop.** For a row or view you replace, store `let row: browser::Events<Message> = events.view()` with it and call `row.on(…)`. The same loop gets its messages. Taking an element out of the page and putting it back keeps its listeners. Dropping `row` removes its listeners, cancels its timers and discards its unread messages. A list that is drawn anew each time needs one view for all its rows, as above. Without the view, each drawing leaves its listeners behind, and memory grows. A development build says so in the console once there are many.
- **`Listen` decides what happens right away.** `instead` prevents the browser's action, `stop` keeps the event from going up to the surrounding elements. `only` takes a named `fn(browser::Event) bool` without `io`. On false, neither happens and no message is sent. That's how to leave a ctrl-click on a link to the browser.
- **`composing` is true for keys that belong to an input method**, also the Enter that accepts its text. Skip those where Enter sends a message.
- **`on_page` hears the window**, as for `"resize"` and `"popstate"`, or the document for `"visibilitychange"`. For keyboard shortcuts use `on_with` on `browser::at("html", io)`.
- **`next(io)` waits, and gives null when stopped.** Two readers at once panic. A task sends with `events.send(message, io)`. A timer (`send_after(300ms, message, io)`) or a frame (`send_at_frame(message, io)`) sends once. Another frame request before the first is read does nothing.
- **Up to 1,000 messages wait.** A `pointermove`, `mousemove`, `scroll`, `resize` or `input` replaces the last queued message only if it came from that same listener. For every point of a stroke use `getCoalescedEvents()` in `js.js` and send batches on a stream. Any other page event that finds no room is dropped, and the next hit has `lost` set, so do slow work in a task, not in the loop. `send` waits for room, except in a task that reads the queue, which would wait for itself: a loop that sends itself more than it reads grows the queue. Timers and frames always find room.

## Fetching

`browser::fetch` waits for the headers. Give it and the body the same `io` for one time limit:

```kova
import std
import std::browser
import std::http

fn main(io: std::Io) !std::IoError {
    let io_load: std::Io = io.within(5s)
    let request = browser::Request.new(http::Method.Get)
    var answer: browser::Response = try browser::fetch("/news", request, io_load)
    if answer.status != 200 {
        return std::IoError.BadResponse
    }
    let text: String = try answer.body->read_all(100000, io_load)
    browser::at("#news", io).set_text(text, io)
}
```

- **A 404 or 500 is an answer.** `answer.url` is the address after redirects. `answer.headers.first("content-type")` gives a header the browser lets the page read, or null.
- **Send JSON with `browser::Request.json(http::Method.Post, note)`**, or bytes with `Request.bytes`. Set a header with `request.headers->put("Accept", "application/json")`. Invalid headers give `BadHeader`. The browser may ignore a header, as `Host` or `Cookie`. Cookies go only to the page's own origin; set `request.cookies = false` to omit them.
- **Read JSON with `try answer->read_json<Note>(100000, io)`** instead of `read_all`. Both limits count bytes after decompression. For a large file, repeat `try answer.body->read(mut buf, io)` until it gives null.
- **A stop or time limit on `io` aborts the request** and gives `std::IoError.Cancelled` or `std::IoError.TimedOut`. An abort by JavaScript instead gives `FetchFailed`, or `BadResponse` while reading the body. For a stop, pass `io.until(stop)`. A stopped read ends the stream; unlike a native `http::Body`, it can’t resume. Dropping an unread body also cancels it. A request may already have reached the server.
- **`FetchFailed` doesn't tell you why.** Check the URL, network and cross-origin rules in the browser's developer tools. The browser doesn't tell the page which failed. If the download breaks off after the headers, the read gives `BadResponse`.

## Calling JavaScript

A package has one ordinary JavaScript file `js.js`, beside its `kova.toml`. `import js` makes its exported functions `js::name(…)`, and the JSDoc block above each is its declaration. This example assumes `js/chart.js` exports a `Chart` class whose constructor takes an element and a `Float64Array`:

```js js.js
import { Chart } from "./js/chart.js";

/** @param {string} id  @returns {HTMLElement | null} */
export function find(id) {
    return document.getElementById(id);
}

/** @param {HTMLElement} panel  @returns {number} */
export function width(panel) {
    return panel.getBoundingClientRect().width;
}

/**
 * @param {HTMLElement} panel
 * @param {Float64Array} values
 * @returns {Chart}
 * @throws {RangeError} if there are no values
 */
export function draw(panel, values) {
    return new Chart(panel, values);
}
```

```kova
import js
import std::browser

struct Report {
    chart: js::Chart,
    wide: f64,
}

export js fn report(id: String, sales: []f64) ?Report!js::Error {
    let panel: ?browser::Element = js::find(id)
    if panel == null {
        return null
    }
    let chart: js::Chart = try js::draw(panel, sales)
    return Report{ chart: own chart, wide: js::width(panel) }
}
```

- **The types are checked in Kova**, as at any call. Kova never reads a body: `tsc --checkJs` and editors check those against the same JSDoc.
- **What a function gives is checked when it returns.** A value of another type than its JSDoc says is a panic that names the function.
- **`@throws` makes the result `T!js::Error`**, with the `name` and `message` of what was thrown. A throw from a function without it that returns no promise is a panic, whose `cause` in JavaScript is what was thrown.
- **An object is a handle,** as `js::Chart`: Kova holds it and never looks inside. It moves like any value of Kova's, `clone()` gives a second handle to the same object, and JavaScript may collect the object once each handle is dropped. If the object needs a `destroy()`, export a function that calls it.
- **No function goes to JavaScript.** Write the listener in `js.js`, and give Kova a [stream](#promises-and-streams) of what it hears.
- `js::` names stay inside the package: a `pub` declaration that other packages see can't name one (`js-in-pub`). Hold the handle in a private field of your own struct.
- During a call JavaScript may not call the same module back: that throws an error in JavaScript.

## Promises and Streams

A function that gives a `Promise` takes `io` last, and one that gives a `ReadableStream` gives a `js::Stream`:

```js js.js
/**
 * @param {string} url
 * @param {AbortSignal} signal
 * @returns {Promise<string>}
 */
export async function load(url, signal) {
    const response = await fetch(url, { signal });
    return response.text();
}

/** @param {string} url  @returns {ReadableStream<string>} */
export function messages(url) {
    const socket = new WebSocket(url);
    return new ReadableStream({
        start(out) {
            socket.onmessage = (event) => out.enqueue(event.data);
            socket.onclose = (event) => event.wasClean ? out.close() : out.error(new Error("the connection was lost"));
        },
        cancel() { socket.onmessage = socket.onclose = null; socket.close(); },
    });
}
```

```kova
import js
import std

export js fn follow(url: String, io: std::Io) List<String>!js::Error {
    var seen = List<String>.new()
    seen->push(try js::load("/news.txt", io.within(2s)))
    var messages: js::Stream<String> = js::messages(url)
    for let text = try messages->next(io) {
        seen->push(own text)
    }
    return seen
}
```

- **The call waits for the promise, and gives `T!js::Error`,** with `@throws` or without. A rejection is the error, and so is a throw. Other tasks go on meanwhile: for several calls at once, `spawn` each in a `taskgroup (io)`.
- **Check `error.stopped`, not `error.name`.** Kova sets `error.stopped` only to `std::IoError.TimedOut` for a time limit on `io` or `std::IoError.Cancelled` for cancellation. A throw or rejection gives `null` in `stopped`, even for a `TimeoutError` or `AbortError`. The error prints as `name: message` either way.
- If `io` has stopped already, the function isn't called. If it stops before the task takes the answer, the stop wins even if the promise has already rejected.
- In an error you make yourself, `js::Error{ name: "Error", message: "no rows", .. }`, `stopped` defaults to null.
- **A last parameter `AbortSignal` isn't in Kova's call.** Kova gives the signal, and it aborts when the wait ends early. If the function ignores the signal or takes none, it may keep working. Its answer is dropped.
- **In an `export js fn` the page's own signal does the same,** as it stops the function's `io`: it ends the wait, aborts the signal that `js.js` got, and rejects the page's promise with the page's reason.
- **`next(io)` waits for a stream's next value.** Null is the end. An error comes after the values Kova has read ahead. Each later call gives the error again. `out.error(…)` discards whatever is still in the browser's queue.
- A `next` that `io` ends has the same `error.stopped` as a promise wait. It takes nothing: another `next` with a fresh `io` can still read the value or the stream's own error.
- Dropping a `js::Stream` cancels it, which calls the `cancel()` that `js.js` gave it. It moves to another task like any value, and has no `clone()`.
- Kova reads up to 1,000 values ahead. Then a stream that heeds its `pull()` waits, and one that doesn't keeps the rest in the browser's memory.

## Types of js.js

| JSDoc | Kova |
|---|---|
| `{number}`, `{bigint}`, `{boolean}` | `f64`, `i64`, `bool`. A `bigint` outside `i64` is a panic |
| `{string}` | `String`, copied |
| `{Uint8Array}` | parameter `[]u8`, result `List<u8>`, copied |
| `{Float32Array}`, `{Int32Array}` and the other number arrays | the same of `f32`, `i32` and so on |
| `{string[]}`, `{number[]}` | parameter `[]String`, `[]f64`, result `List<String>`, `List<f64>`, copied |
| `{Chart}`, any other name with a capital | `js::Chart`, a handle |
| `{HTMLElement}`, `{SVGElement}`, `{Element}` and their kinds, as `{HTMLCanvasElement}` | [`browser::Element`](#the-page). One of another kind is a panic that names both |
| `{T \| null}` of any of these | `?T`. In a result, `undefined` is null too |
| no `@returns`, or `{void}` | nothing |
| result `{Promise<T>}` of any of these | `T!js::Error`, and the function takes `io` last |
| result `{ReadableStream<T>}`, `T` without `null` | `js::Stream<T>` |
| last parameter `{AbortSignal}` of a function that gives a `Promise` | not in the call: Kova gives it |

- `any`, `Object`, a choice such as `{string \| number}`, callbacks, records and arrays of objects are `js-type`, with what to write.
- For the few names that Kova reads otherwise, as `Map`, give the type a name of your own by `@typedef`, as `/** @typedef {Map<string, number>} Index */`. Where a `@typedef` names text, a number or a choice, write that type itself in place of the name. One that names an element makes it a handle with that name, not a `browser::Element`.
- An `async function` without a `@returns` gives a promise of nothing. With one, that says `{Promise<…>}`.

## What Is Read

Kova reads `export function name(a, b)`, `async` or not, with plain parameters, and the `/** … */` just above it. Each parameter needs a `@param {type} name`. Other forms may stand in `js.js`, and are an error only where Kova calls the name (`js-form`): `export const f = …`, `export { f }`, a default value, `...rest`, `{ a }`, a generator, a class, a JSDoc `@type`, `@template` or `@overload`.

- A function is called by its name as written, `js::createChart`. A parameter's name is in snake_case in Kova.
- A name that starts with a capital or that Kova uses itself, as `match`, `main` or `io`, can't be called: rename the function.
- A `/` can divide or begin a regular expression, and after a `}` only a full parser could say which. Reading `js.js` ends there. Functions above that line work; for one below it the error names the line: put a `;` before the regular expression, or move it into a function.
- `js.js` may import files in the folder `js/` beside it, a library's own included, as `"./js/chart.js"`. Another path is `js-import`. A bare name, as `"chart.js"`, is left as it is for the page's import map or bundler.

## Where It Runs

- **A program with a `main` that calls a `js.js`** builds to a page with `app.wasm` (`app.c.js` with C) and an `app.js` that starts it: `<script type="module" src="app.js"></script>`. `kova run` serves its page ([A Page](platforms.md#a-page)). Its tasks may call JavaScript, and other tasks go on only once such a call has returned. A library has the three files [above](#the-module).
- Beside them, `js/PACKAGE/` holds the package's `js.js` and its folder `js/`, unchanged. A dependency's stand in a folder of their own.
- `kova check` checks the calls on every target the package lists, and `targets` must have `browser-wasm`. Only a page has JavaScript: a program or a test on a computer that gets to such a call panics.
- A program can `import c` and `import js` together, in `src/` or `cmd/NAME/`. A game can draw with raylib and keep a score in `localStorage` through `js.js`. A task waiting for a promise or the next item of a stream lets the game loop go on. Leave `-sMODULARIZE`, `-sEXPORT_NAME` and `--closure` out of `EMCC_CFLAGS`: the page starts C through the global `Module`, and Closure cannot compile the private fields used by tasks.
