# JavaScript

Part of the [design brief](README.md). Related: [C ABI](c-abi.md) (`export c fn`, the same idea for C), [Modules and packages](modules.md) (`targets`, visibility), [Concurrency](concurrency.md) (tasks, `lock`), [Errors](errors.md).

JavaScript and Kova call each other in a page. Kova calls the functions of a package's own `js.js` ([Calling JavaScript](#calling-javascript)). The other way, a library written in Kova is an ES module to a page: its author marks what the page may call, and the compiler writes the rest. A build for `browser-wasm` writes three files: the module, the script that loads it, and that script's types. A library with C of its own isn't built yet, and is an error.

```kova
export js fn search(index: Index, query: String, limit: usize) List<u32> { … }
export js fn render(markdown: String) String!RenderError { … }
export js fn load(url: String, io: std::Io) Index!LoadError { … }
```

```js
import { instantiate } from "./notes/app.js";

const notes = await instantiate();
const signal = AbortSignal.timeout(5000);
const index = await notes.load("/notes.idx", { signal });
const hits = notes.search(index, "raylib", 20);
index.free();
```

## Declaring

- **`export js fn` is a function JavaScript calls, as [`export c fn`](c-abi.md) is one C calls.** `export` alone is an error that names both. It is a free function, in any module, and Kova calls it as any other; `pub` and `public` say what other Kova code sees, and are independent of it. A first parameter of the module's own type is allowed, as it is for C.
- **There is no `js fn` without `export`.** A `c fn` exists because C calls functions through pointers. No function crosses to JavaScript or from it as a value, so there would be nothing to mean.
- **`export js` goes on nothing else.** A struct needs no mark, since JavaScript never sees its fields; a constant is a function that returns it. Each other place is an error that says what to write.
- **One declaration serves one side.** For C and JavaScript both, a plain function and two thin ones: names, errors and results differ on the two sides anyway.
- **It is checked on every target the package lists,** so an error shows on the author's desktop, and its signature is the same on each.
- **A package has a `main` or exports for JavaScript, not both.** One output is a page's program and the other a module, and a package that would be both has no clear answer to what its `app.js` does. A program in `cmd/` is separate.
- **A dependency's exports are its own.** They aren't part of the module of a package that uses it, as with C's header.

## What crosses

One table in the compiler ([`tables/javascript.kova`](../src/tables/javascript.kova)) says for each type whether and how it crosses, for a parameter and for a result. It holds whichever side calls.

| Kova | JavaScript |
|---|---|
| integers up to 32 bits, `usize`, `isize`, `f32`, `f64` | `number` |
| `u64`, `i64` | `bigint` |
| `bool` | `boolean` |
| `String` | `string` |
| numbers: `[]T` as a parameter, `List<T>` as a result | the array of that number, as `Uint8Array` for `u8` |
| `[]String` as a parameter, `List<String>` as a result | `string[]` |
| a struct of a package | an object of a class of its name, with a `free()` |
| `?T` of a row above | `T \| null` |
| `T!E`, a result | `T`, and the error is thrown |
| `io: std::Io`, last | the result as a `Promise`, and `options?: { signal?: AbortSignal }` last for an export |

- **Text and arrays are copied, both ways.** A view of Kova's memory goes empty in JavaScript when that memory grows, which any allocation may do. 10 KB costs microseconds.
- **So `mut` on them is an error:** JavaScript would never see the change. An image filter takes `pixels: own List<u8>` and returns it. `own` on a parameter that is copied anyway gives the body the copy, where a borrow would make it copy again.
- **A result is an owner, never a view,** as at an `export c fn`.
- **A struct is a handle.** It is borrowed by `x: T` and `x: mut T`, given up by `x: own T`, and a returned one is JavaScript's to free. As for C, `own` is allowed on plain data too, since what JavaScript gives up is the object, and `mut ?T` is an error. One plain struct may be a handle for both sides, and an `export c struct` is one for JavaScript too.
- **`usize` is a `number`, `u64` a `bigint`,** by type and never by value, so that a count doesn't change its type as it grows. A page's `usize` has 32 bits.
- **An enum doesn't cross yet.** C gets one as a handle, but JavaScript has a better form for it, a string or a tagged object, and a handle now would be in the way of that. The error says to return a `String` or a number, or a struct that holds it. An error's enum is no value here: it is thrown.
- **A list of structs, a `Map` and a type of `std` don't cross.** A struct that holds one does, with a function for each thing a page reads from it. An element of the page crosses to and from a `js.js` alone, which is where one is needed.

## The module

- **`instantiate()` is all a page must know.** It loads `app.wasm` from beside `app.js`, by `new URL("./app.wasm", import.meta.url)`, the one form that browsers, bundlers, workers and Node all understand. Each call gives a program of its own, with its own memory; the compiled code is shared.
- **All arguments are checked before any is taken,** so a call that throws a `TypeError` has changed nothing. JavaScript would turn `-1` into 4294967295 and `"5"` into 5 in silence.
- **Use after `free()` is an error that names the parameter,** as is an object given up by `own`, one that is two arguments where either is changed or kept, and one of another `instantiate()`. Each would be a write to memory that is something else by then.
- **A second `free()` does nothing,** as with `close()` elsewhere in JavaScript, so that cleaning up needs no condition.
- **Nothing is freed by JavaScript's garbage collector.** It may run late or never, and would hide a leak until the page is large. A development build warns of an object that it finds forgotten.
- **A panic ends the instance.** Its message goes to the console and into the `Error` that is thrown. A page that wants to go on calls `instantiate()` again, and only a page can know what to do with the state that is lost.
- **A thrown error is an `Error` with the type's name and the value's text.** A class for each error type would be one more thing to import, for a test that `error.name` does.

## Waiting

- **With `io` last, the call is a `Promise`;** without it, it is an ordinary call that runs to its end. The signature so says on both sides whether it waits. An `io` that the body doesn't use gets no warning there: it is what lets a `lock` wait.
- **Each such call is a task of its own.** Several run at once, and each can hold a `lock`. Nothing in the program waits for them, which no Kova code can write: the page does.
- **The page can pass `{ signal }` last, as with `fetch`.** Options follow all the declared arguments, even a `?T` given as `null`, so each argument has a fixed position.
- **An abort stops the `io`, and the promise is rejected with the signal's reason once the function has ended.** The reason is what the web's own functions reject with, so a page has one test for all. The function's result is dropped, even a good one: a stop can end a loop early in a way that looks like success, and a page that has aborted wants no answer. The browser's `fetch` rejects at once. Here that would leave a function running with objects that the page believes are its own again.
- **An object is borrowed until the promise settles,** by the rules that borrows have in Kova: many calls may read it, and one that changes it has it alone. A free in the middle of a call would be a use after free, so `app.js` refuses it. Letting the free wait for the call instead would hide who still uses the object.
- **A panic rejects every call that waits, with one error.** Their stacks are gone, and a promise that never settles is the worst answer.
- **Everything rejects, nothing throws,** a wrong argument included, as with an `async` function and all of the web's own that give a promise.
- **A call starts while fewer than 1,000 of the page's 1,500 stacks are in use, and after the tasks that other calls have started;** the rest wait for their turn. A program that starts too many tasks panics, but a page makes thousands of calls by one `Promise.all`, and a panic would take all of them. A limit on the calls alone would let 1,000 of them start before the first has a stack for its tasks. So calls that wait for each other in larger numbers never end, and the panic is left for calls that start many tasks after a wait.
- **A browser that can't suspend WebAssembly runs the rest of the library.** A function with `io` rejects there, also one that wouldn't have waited: whether it works must not depend on what it meets.
- **An export without `io` that can reach a `lock` is an error** (`export-wait`) that names the lock and the way to it. JavaScript's ordinary call can't wait, and a task may be parked inside its `lock`. The compiler follows calls, function values, interfaces, and type arguments, in dependencies too. A function kept in a field may be named far from the call, so one that calls such a value leads to every function that is named as a value of that type.
- **`lock` is all it asks about.** Everything else that waits takes a capability, which such an export has no way to get.
- **`std`'s own locks don't count.** A regular expression locks its tables to fill them, so the rule read to the letter would make a `Promise` of every search that uses one. Nothing waits inside those locks, so on a page's one thread they are never found taken.
- **A `lock` in a type's `cleanup` doesn't count:** the value is nobody else's by then, and a field that points to a mutex of another value is an error (unless `ptr::cast` hides it), so no task can hold it. Otherwise each function that only borrows a value of such a type would need `io`, and `free()` in JavaScript could not be an ordinary call.
- The rule doesn't ask whether anything waits inside a package's lock, though one in which nothing does is as safe: an `io` call added in one function would then break an export in another module.

## Names

- **JavaScript uses the name as written,** `new_index`, so one search finds it in both languages.
- **An export is a method of the object that `instantiate()` gives,** so a word JavaScript reserves is an ordinary name: `notes.delete(id)`. Parameters are never named by a caller, so they may have any Kova name. Declarations keep those names where TypeScript allows. A name like `await` that only JavaScript forbids gets a private `$` suffix in the method, not in its documentation or errors.
- **Six names are taken:** `then`, since `await` calls it on whatever it is given, `constructor` and `__proto__`, which JavaScript objects have, and `instantiate`, `free` and `memory`, kept for the module itself. Nor is there an `export js fn main`: `main` starts a program.
- **One name, one function:** two `export js fn`s of one name in a package are an error, whatever their modules, and so are two structs of one name that JavaScript gets classes for, and a struct with the name of a JavaScript type the module's types use, as `Promise`.

## Calling JavaScript

```js
/** @param {HTMLElement} panel  @returns {number} */
export function width(panel) { return panel.getBoundingClientRect().width; }
```

```kova
import js

let wide: f64 = js::width(panel)
```

- **A package's JavaScript is one ordinary file, `js.js`, as its C is in `c.h`.** `import js` binds it, and `js::` marks each line whose effects nothing checks.
- **A declaration is written once, in JavaScript, and served unchanged.** Its types are the JSDoc that `tsc --checkJs` and editors read too, so no file of bindings can disagree with the code. The build reads names and types and never a body.
- **Only `export function name(a, b)` is read.** Any other form is an error where Kova uses the name, with the form to write, and nowhere else: `js.js` is the author's, and may hold what Kova has no use for.
- **An error is better than a wrong reading.** JavaScript can't be cut into words without a full parser: after a `}`, a `/` divides or begins a regular expression by what came long before. There the reader stops. What stands above is right, and a name from below is an error that names the line.
- **What crosses follows [the same table](#what-crosses), read from the other side,** and is copied. A `number` is `f64`, since that is what it is: an integer would need a check at each call that a JSDoc type can't ask for.
- **A result is checked when it returns,** because JSDoc is a promise nobody keeps for the author. A wrong one is a panic that names the function. Kova checks the arguments, except for the kind of an element.
- **For a call that gives no promise, `@throws` decides between an error and a panic.** A throw that nobody declared is a mistake in `js.js`, as an index out of range is in Kova.
- **An object is a handle that moves.** Kova can't look inside, so it has no fields; `clone()` is another handle to one object, and dropping the last lets JavaScript collect it.
- **A function that gives a `Promise` takes `io` last and gives `T!js::Error`.** It is a wait like any other of Kova's: the task waits, the others go on, and a time limit or a stop ends it. The error is always there, as each wait can end early.
- **`js::Error.stopped` says whether `io` ended the wait** for a promise or a stream value. It is `std::IoError.TimedOut` or `std::IoError.Cancelled` then, null for anything JavaScript throws. The names `TimeoutError` and `AbortError` are for display: JavaScript can throw either too. A rejection wakes a task but gives it no error until it takes the answer. If `io` has stopped by then, the stop wins. One error type keeps `try` and the fields `name` and `message` for all three cases. `std::IoError` alone would lose those details.
- **A last parameter `AbortSignal` is Kova's to give.** It aborts when the wait ends early, so that the function can stop too, and never after the answer. Without one the work goes on, and its answer is dropped when it comes: the function may have done what it was asked, as a request that timed out may have. An `io` that has stopped before doesn't call the function at all.
- **What gives many values gives a `ReadableStream`,** the browser's own form for a socket, clicks or a download. In Kova it is a `js::Stream<T>`, whose `next(io)` gives the next value, null at the end, or an error. The obvious other form, a function that waits for the next one, loses what comes between two calls.
- **Up to 1,000 values of a stream are read ahead,** since a browser drops what nobody has read when a stream fails. Kova gives the values it has read, then the error. This bounds only what Kova keeps: a source that ignores back pressure can still fill the browser's queue.
- **A `next` that ends early loses nothing,** and the value is the next call's. Dropping the stream cancels it, and one inside a promise that nobody waits for any more is cancelled when it comes.
- **No function goes to JavaScript.** A callback would run Kova code at a time no line of Kova names. A listener stays in `js.js`, and feeds a stream.
- **`js::` names stay inside the package.** Another package would otherwise depend on the JSDoc of a file it never sees.
- **`js.js` imports only from `js/` beside it.** Then what a build must copy is two names, without following imports through a third-party library, whose own imports can be computed.
- **An element of the page is a [`browser::Element`](#the-page),** in place of a handle of `js.js`'s own, so that one made by `std` goes to `js.js` and back. The kind that the JSDoc names is checked both ways when the call runs: Kova has one type for all kinds, so its checker can't.

A program, including one in `cmd/`, may use C, `js.js` and `std::browser` together. The page imports the same JavaScript whether the program links C or not ([Calls of JavaScript](compiler/wasm.md#calls-of-javascript)).

## The page

`std::browser` has a page's elements, its address, and the text that the browser keeps for a site.

- **One type for all elements.** A class for each tag would be a second copy of the browser's list, and a cast at each `at`. What only some have, as `value`, is a panic on the others that names the tag.
- **What most programs do has a function, and the rest is `js.js`,** which takes elements. The browser has thousands of functions, and each of them here would be one more to know.
- **Functions, not fields,** and each takes `io`: they read and change what is outside the program, and a line that does shows it. None waits.
- **Setting what is so already does nothing.** So a program can set all it shows after each change, and needs neither a copy of the page nor a comparison of its own. The browser alone would drop a selection for the same text set again.
- **Nothing in the page is null from `find` and a panic from `at`,** as with a list's items: most selectors name what the author wrote in the page's own HTML.
- **`store` gives a `bool` that must be used.** The browser refuses when the site's room is used up or the user forbids it, and what isn't kept is a user's work.
- **For another target the import is the error,** on one line, and not each call. A dependency that imports it is let through, as its other functions may be what is used: what makes an element or asks of the page is marked `#needs(page)`, and a line that leads there is told, as for [what a page lacks](modules.md). A program without the module pays nothing for that.
- **`go` gives a `bool` that may be dropped.** The address is often a link of the page's text, as in a router, so another site's is no mistake of the program's. Most calls name a path of the program's own, and have nothing to ask.
- **What panics is what the program's author wrote wrong:** a tag, a CSS name, an element without a `value`. It shows the first time the line runs. A selector or a class made of a user's text is the exception, as in JavaScript, and the documentation of both says so.

**Text never becomes code,** since a program shows what other people wrote. Each way there is, and what is done:

| Way | What is done | Why |
|---|---|---|
| `innerHTML` and its like | not there | `set_text` and `create` do what it is for |
| `on…` attributes, `srcdoc` | a panic | their text is code, or a whole page with the site's own rights. No text is safe there, so to set one is a mistake of the program's |
| `javascript:` in `href`, `src`, `action`, `formaction`, `data`, with any prefix (`xlink:href`), and however spaced | becomes `about:blank` | here the text is often a user's link, and one bad link shouldn't end the program |
| `<script>` | not made, and neither its text nor its attributes set | its text and its `src` are code |
| `<base>` | the same | it decides where every relative address is loaded from, scripts too |
| `<animate>`, `<set>` of SVG | the same | they set another element's `href` later, past the check |
| `<iframe>`, `<object>`, `<embed>` | allowed | a `data:` page in one runs its code, but gets at nothing of this page (tried in the three browsers), and any other address is a site's own page |
| `<style>`, `style`, `<link>` | allowed | CSS runs nothing. It can hide things and load pictures, so a program shouldn't put a stranger's text there |
| `<meta>` | allowed | the three browsers ignore `javascript:` in its `refresh`, and a policy in it only forbids more |

What a page needs of these is written in its HTML or in `js.js`, which the author vouches for.

### Events

One loop owns the page's state. It reads `Events<M>.next(io)`; a task sends it a message with `send`. This is a queue rather than a set of callbacks because a call such as `focus` can itself fire an event. Calling the loop then would change state under the call that owns it. A second reader panics: there is no right choice of who gets a message.

- **Take a snapshot in the listener.** By the time the loop reads it the fields of the form may have changed. A named `Listen.only` without `io` is the one test that runs then, to decide whether to enqueue and whether `instead` and `stop` apply. The loop is too late to prevent a default action.
- **Only the tail can be replaced**, by another `input`, `scroll`, `resize`, `mousemove` or `pointermove` from the very same listener. Replacing further back puts typing after a submit before it. A drawing program that needs every point uses a stream from `js.js`. At 1,000 queued, `send` waits. The browser can't wait: a dropped event sets `lost` on the next hit instead of making a user's action panic.
- **A task that has read the queue never waits to send to it**, nor does any before the first read. The page's user can fill the queue, so a loop that sends to itself could otherwise stop for ever through no mistake of its author. Such a send goes past the 1,000, as do timers and frames: the program asked for each, so their number is its own. Every task that ever read counts, not the last alone, or a loop would hang after a dialog's task had read for a while and ended.
- **A registration lives with the `Events` value it was made on.** A row that comes and goes holds `events.view()`: one field for all its registrations. This keeps a detached view working, but a discarded view leaves no listeners, timers or stale clicks. Who forgets the view leaks, so a development build counts the listeners on elements out of the page and names the fix in the console. In a router, putting the row id in the message makes comparing elements unnecessary.
- **Not the browser's collector.** After a million rows in Firefox, waiting for the collector to free each message retained 618,292 at the peak and 224,500 after ten idle seconds. A message that itself holds the element would never go. A number on the listener alone can carry a row id, but not a message with text or a handle: a table behind the number has the same lifetime problem.

## Fetching

- **`browser::fetch(url, request, io)` uses the page's Fetch API, not `http::Client`.** The page has no pool of its own, can't set every header, follows redirects itself and may hide the reason a request failed. The URL comes first as in JavaScript: a `Request` first would make `fetch` a method on it. A relative URL starts at the page's address. Cookies are for the same origin only, or omitted with `request.cookies = false`.
- **Keep the parts that do mean the same thing.** `browser::Request.new`, `.json` and `.bytes` take an `http::Method`; the request and response have `http::Headers`. A status is a `u16`, even a 404. A response has the final `url`, a body that implements `std::Reader`, and `read_json<T>` like the native client's. The browser undoes compression before any read or size check.
- **Each wait takes `io`.** Only a stop of `io` gives `Cancelled` or `TimedOut`, never the name of a JavaScript error. Stopping a fetch aborts it; stopping a body read or dropping an unfinished body cancels the download rather than keeping the connection and unread data. No stop can undo a request already sent. A failure the browser doesn't explain is `FetchFailed`: cross-origin rules and no server look the same. A broken body gives `BadResponse`.
- **Errors are `std::IoError`** so the same `try` handles the request and the body. The `FetchFailed` message costs 105 bytes even in a release page that prints an I/O error but never fetches (14,609 to 14,714 bytes of WebAssembly). A page that only sets an element's text is unchanged.
- **Use `js.js` for other Fetch options**, including cross-origin credentials, cache and redirect policies, `FormData`, upload streams and access to the browser's `Response` object. None can override the browser's rules.

## Alternatives considered

| Alternative | Why not |
|---|---|
| `camelCase` names in JavaScript | JavaScript's habit, but a name would be spelled two ways, and two Kova names could become one |
| A mark on the struct, as `export js struct` | It would say nothing that the signatures don't, and suggest that the fields can be read |
| Views of Kova's memory in place of copies | Any allocation can empty them, in the middle of a call |
| `js fn` declarations in Kova for functions of `js.js` | Two texts of one signature, which can disagree |
| A full JavaScript parser | A second language to follow for a few lines of declarations |
| A stream as a `std::Receiver` | A channel has no error at its end, and every program with a stream would carry channels |
| A two-case `js::StopReason` for `error.stopped` | It would rule out a hand-written `NotFound`, but callers would have to translate the same two reasons back to `std::IoError` to pass them on. It saves only 2 bytes in a 98 KB program with promises and streams. |
| A promise as a value, waited for later | Two forms of one call. A task that waits is what Kova has for work beside other work |
| `mut []T` that copies back | Costs a second copy at every call, and hides it |
| A `lock` that can't wait where there is no `io`, checked at run time | A panic that depends on what another task happens to hold |

## Open questions

- **Should JavaScript see `loadIndex` for `load_index`?** As written, until libraries in use say otherwise.
- **What form does an enum have?** A string for one without fields, and an object with a tag for others, are the likely answer.
