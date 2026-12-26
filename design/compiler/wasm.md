# WebAssembly

[Build implementation](build.md#implementation) · [Core SSA](core.md) · [C in a browser](../c-abi.md)

A program for a page (`browser-wasm`) goes through the same check, plan, translation and optimiser as any other. From there [`wasm/`](../../src/wasm/) writes a function's code from its verified [graph](core.md), in place of the [machine form](machine.md): WebAssembly has typed locals and an operand stack, and the browser selects its processor's instructions and allocates its registers, so a second form with locations and edits has nothing to say here. The result is an `image::Fragment`, as on every target, so that a release build still writes only the bodies that something reaches. `object.kova` makes the fragments one [WebAssembly object](build.md#wasm-objects), and Kova's linker joins it with the runtime's.

| File | What it decides |
|---|---|
| `control.kova` | The order of the blocks and their nesting. |
| `homes.kova` | Where each value is, and the frame. |
| `emit.kova`, `call.kova`, `memory.kova` | One function: its instructions, calls and panics, loads, stores and copies. |
| `scalar.kova`, `vector.kova` | One operation on numbers, checks included, or on 128 bits. |
| `code.kova` | The bytes, the locals, and the names to fill in. |
| `object.kova` | All fragments as one object. |

## Control flow

A branch can only leave blocks and loops that are around it, so the blocks are ordered by the dominator tree (N. Ramsey, "Beyond Relooper", 2022). No block is written twice, and no variable says where control goes next. That works for each graph whose loops are entered by their first block alone. Lowering makes no other, and one that a fault made stops the compiler, as a fallback would never be tested.

## Values

One scan over each block, from its end, gives each value one home.

- **On the stack:** read once, in its own block, with no write or call between it and its reader if it reads memory. It is written where it is read.
- **Made again** at each use: constants, addresses, and an address with a constant step, which goes into the load's or store's offset.
- **A local:** all others, parameters of blocks and results of calls. A value that one block alone reads gives its local back after its last use, to a later value of its type, and any other once all that its block dominates is written. So a `match` with thousands of arms has a few locals, not thousands: a browser's first compiler takes memory for each local in each open block.

The alternative was one local for each value, which is simpler. A browser's optimising compiler makes the same code of both; its first compiler, which runs a page's first seconds, gives each local a place in memory and copies there and back.

**Integers under 32 bits are held extended by their own sign,** as in native registers and as C passes them, so a call or a callback needs no repair.

**An offset adds without wrapping,** unlike the addition it stands for, so only a step forward goes into one.

## Memory

A slot, a local whose address is taken, lies in the function's frame on a stack in linear memory, of 4 MiB. The stack comes first and grows down: one that overflows traps. It is as large as it is because slots don't share bytes, so that deep recursion ends at the browser's own limit in most programs, where the error says what happened; what no call reaches takes no memory.

The built-in linker normally declares only an initial memory. For an embedded program, `build --internal-wasm-maximum-pages=2048` also sets a maximum (128 MiB). It must fit the stack and data rounded up to 64 KiB pages and cannot exceed 65,536 pages. This limits linear memory, not browser memory. The maximum belongs to the link, not to reusable code: browser builds always link anew, and the memory section distinguishes outputs with different limits.

## Standard library for a compiler running in a page

`kova --internal-browser-std DIR` writes into an existing empty directory. It verifies the installed snapshot, follows parsed imports from `BROWSER_ROOTS` in [browser_std.kova](../../src/browser_std.kova) and runs the declarations producer for `browser-wasm` on those files. This is a new prefix, not a slice of a larger one: slots, import ordinals and layouts all refer to its own sorted paths. Keep the checked generic bodies and index the included modules for search, so diagnostics only suggest available names. Keep all module names, so the caller can distinguish an omitted import from a misspelling.

`std.json` binds the compiler build (`kova-runtime/std.inputs`' first 32 bytes), producer host, target, expected prefix stamp, paths and module names. It lists the SHA-256 of `std.bin`, `runtime-dev.o`, `std.o` and each `header-N.bin`. The stamp covers the selected paths in addition to the build, host and target. Moving an installation does not change the bundle. A different producer host or toolchain can change the stamp or runtime objects, so publish one build for all readers. Header order is by first `import c`, not by directory. Each header records that site's file number among Kova files, line, column and text. Its bytes are the producer's target table without the disk receipt. When a lowered slot names a position in a table, the browser and the command publish the same names and callbacks.

Pin the build and SHA-256 of `std.json` with the compiler. Before passing bytes to it, call [readStd](../../tools/playground/std.mjs) with an async reader by file name and `{ build, sha256 }` in lowercase hex. A mismatch rejects the whole load. Use the manifest stamp and paths to open the prefix; never take the expected stamp from the image. Pair `manifest.headers` and `tables` by index for `BrowserTable`. After `publish_executable_library`, call `PrefixTemplates.publish_browser_headers` with these tables. A missing required table is a row error, not an empty set of declarations. Keep `program.c_tables` before `finish` and pass them as the fourth argument to `NativePipeline.written`.

## Tasks

The transport for [tasks that suspend](build.md#implementation) is `os/browser/tasks.h`, with `tasks.mjs` for what only JavaScript can do: hold a promise, set a timer, ask for a turn.

- **The browser suspends a stack** (JavaScript Promise Integration, JSPI). `main` and each task's stack is a call whose result is a promise. The alternative was to rewrite functions into state machines, which makes all code that may wait larger and slower, and needs a second way to generate it. A program that never waits uses none of it, and runs in a browser without JSPI; one that does wait there ends with an error that names the versions that have it.
- **The runtime keeps the order, not the browser's queue of promises.** A stack that has to wait names the one that goes on. So one runs at a time, what a panic leaves behind can't go on, and tasks that end without a wait run one after the other on one stack.
- **The page has a turn after 8 ms,** so it draws and answers while tasks work. The runtime looks at the clock as a task waits, ends, locks, or asks whether it has stopped (`io.cancelled()`), which are the points where a `cpu` task gives up its slot on other systems. A program that has started no task and not waited has no turns to give: that look would bring all of this into every program, as each write asks whether it has stopped. A task that does none of these holds the page as long as it runs: there is one thread, and nothing interrupts it.
- **Switch stacks before C takes a frame.** The page may call into the program while a task waits. Even one local left on the page's stack, such as the address of the task to free on return, could then belong to another task. So `kova_page_task` holds that address in a WebAssembly local and restores the page's current stack pointer before freeing the task. With C, every switch sets Emscripten’s limits before the stack pointer, as its fibers do: its checks can apply to the write itself. An exception skips the return, so the page restores its saved stack when it stops the program.
- **A task's locals in linear memory** have a block of 256 KiB, which costs addresses alone until it is touched. It has no unmapped page below it. So the code generator marks where a function has taken its frame, and the linker writes a comparison with the end of the running stack there, in a program with tasks alone. It leaves 64 KiB below, as C has no such check: the largest frame of `std`'s C has 36. A task that runs on the stack of its block's `}` finds 128 KiB there for Kova's locals, so that is what a task can count on. Which programs those are is known only at the link, as `std` and packages are compiled before.
- **1,500 stacks at most,** and a panic that says how to need fewer. Firefox gives a page 1,960 and then refuses, and Chrome's page dies at some 14,000. A `cpu` block's `}` runs its own tasks on its own stack, so a recursion of blocks needs few.
- **A deadlock is a panic,** where `main` waits, nothing can run, no timer is set and no task waits for JavaScript. A page calls nothing of a program that has a `main`, so nothing could wake it.
- **What the page calls can't wait,** but for a library's [calls with `io`](#a-library-for-javascript), as nothing under such a call can be suspended: a wait there is a panic, and a `cpu` block's `}` runs all of its tasks itself.
- **After `main` ends** no task is left, by the rules of `taskgroup`; after a panic each waiting stack is ended by an error, as the browser would keep it for ever.

## Calls of C

- **How a struct travels follows from what it holds alone** (`abi/wasm32.kova`), as Clang has it. One that is exactly one number, through any nesting, arrays of one item and unions, travels as that number. One that holds nothing is no parameter. Every other travels by the address of a copy that the callee may change, and as a result into memory whose address the caller passes first. There is no register to choose, so the plan of a call has no placement for this target.
- **The graph names a struct by its address on either side.** So a struct that comes as a number gets a place in the function's frame, where it is stored first.
- **Variable arguments** stand in one block of the caller's frame, each at a multiple of its own size, and the block's address is the last argument, 0 without any.
- `tools/c_record_fuzz.py` compares random structs and variable arguments, both ways and through pointers, with what `emcc` compiles.

## A program with C

- **Emscripten links it.** `kova` writes its one object and gives it to the user's `emcc`, with the package's C, `std`'s C and the runtime, all compiled by that `emcc` from source, as for another Linux. `kova` ships and fetches nothing of Emscripten's. The result is one script with the module in it, `app.c.js`, which `app.js` starts; a file that a user's `EMCC_CFLAGS` makes `emcc` write beside it is an error.
- **Keep large calls in release builds.** [Kova's inliner](optimiser.md#inlining-and-specialisation) can keep a call in a loop, but Binaryen can put the function back into its only caller. A game enters `main` once: Chrome and Firefox can compile faster code for it but never enter it. A separate function called each frame can use that code on the next call. Binaryen has no corresponding test of the call site. At `-O2` we limit its single-use rule to 1,600 expressions (`--one-caller-inline-max-function-size`), not bytes. In a raylib replay this cut the largest body from 158 KB to 31 KB and left two small integer programs byte for byte the same. Limits of 100 and 400 split more calls without a consistent gain in the game. At 100 a straight-line calculation ran nearly twice as fast in Firefox but slower in Chrome.
- **`--fatal-warnings` always:** without it, a C function used with other types than its definition's is a warning, and the call traps when it is reached.
- **`mimalloc` for the heap.** Kova takes a block whose size is a multiple of 16 to start at one, as in every 64-bit C library. Emscripten's default heap gives multiples of 8.
- **The runtime prints, reads clocks and takes entropy through Emscripten's C library** (`os/browser/system.h`), not through JavaScript of its own, so that what C and Kova print stands in one order.
- **A panic, and `exit` in C, end the whole program,** also in a call by the page while the program waits, where Emscripten's own `exit` and a trap end that call alone: `main` doesn't go on. After a panic, listeners that C gave the page are still called. The panic's message is printed, with its place, but no [trace](build.md#wasm-trace): the module is Emscripten's, and has no map of Kova's calls.
- **C libraries** (`[c] libs`) are the user's, built by `emcc`, and `EMCC_CFLAGS=-L…` says where they are. `LIBRARY_PATH` names this machine's, and `emcc` doesn't read it.
- **Only a stack switch needs JSPI.** The same switch that keeps `kova_page_task` without C imports `kova_js_suspend` with C. Emscripten links the scheduler for that import, not for notifications or event filters, which can be present without a single wait. A game can return from `main` and draw in a callback registered with `emscripten_set_main_loop_arg`. Even if a linked function can wait, a browser without JSPI runs the program until it actually suspends.
- **C waits as on a desktop** (`os/browser/emscripten.h`, `emscripten.js`). `emscripten_sleep` and `nanosleep` are the runtime's, and wait as a [task](#tasks) does, so other tasks run meanwhile, and two may wait in C at once. raylib's ordinary loop ends each frame in one or both, so a game needs no other loop for a page. A callback from the page, as for sound, may not wait itself. Returning from `main` clears the running stack just as suspending it does: later frame callbacks have no suspended caller to return to. Emscripten's own functions that suspend C, and `EM_ASYNC_JS`, are errors at the link. A sleep of up to 16 ms ends at the next frame, because by a timer a loop of 60 frames a second would miss every other one.
- **C on a task has the task's 256 KiB of stack,** and only `main` the 4 MiB that a program with C is linked with. Kova's functions check that C has 64 KiB left; C doesn't check, so a mark at the stack's end is looked at whenever the task gives up the thread, and a mark written over is a panic.
- **Such a program has no deadlock panic,** as C can have the page call it, and that call may wake a task.

## Tests in a browser

`kova test` links all tests as one program, as for any system without `fork`, and serves it with its page from a port of 127.0.0.1 that the system picks (`src/browser`, `src/page_tests.kova`). It starts the browser on the first test's address. The page (`os/browser/test.mjs`) runs its one test, sends what that printed and how it ended back to the server, and gets the next test's address as the answer.

- **No protocol of a browser's is needed,** so any browser works that takes an address. The alternative, the DevTools protocol, is Chromium's alone, and would tell nothing more that a test needs.
- **The program is started by the `app.js` that a build has** (`js::Shared.tests`), with `main`'s arguments and result added, whether it calls a `js.js` or not. One with C has the `app.js` that a build of it has too (`os/browser/script.mjs`), whose `Module` says what to print to. So there is no second way to start a program.
- **A page for each test,** because a page keeps what a test left in it: elements, listeners, globals. All are one site to the browser, so each page is answered with `Clear-Site-Data`, which empties what the last one stored. The next page takes 20 to 60 ms; a browser for each test would take 300 or more. One after the other, as pages of one site share a thread, and a tab behind another gets few timers.
- **A page that dies can't say so,** so each holds one request open for as long as it lives, and ends it when it is left: Chrome would keep it, and the page, to go back to. When its connection ends before the test has, the test failed, and the rest go on in a new browser. A test over its time limit ends the browser too, as nothing else stops a loop in a page. The clock starts when the module is ready to call `main` (with C, in `onRuntimeInitialized`). A timed test reports its return before waiting for uncaught errors and sending its output. Loading and reporting each have a minute of their own.
- **Only this run's pages are answered.** Every address starts with 128 random bits. A process's arguments are open to every user of the machine, so the browser is started on a file in its profile, closed to others, that leads to the address. The bits must match, and a request whose `Host` isn't the server's own is refused: a site whose name leads to 127.0.0.1 has another.
- **What nobody caught fails the test:** an exception in a timer or a promise that nobody waits for would otherwise pass unseen, as a passing test's output isn't shown. `alert`, `confirm` and `prompt` throw, because without a window they wait forever.
- **Nothing is left behind.** The run's temporary directory holds each browser's profile, which is its `TMPDIR` too, as Chrome and Firefox leave things there when they are killed. That directory is in `/tmp` and not the developer's `TMPDIR`, because Chrome ends at once if the path of its socket is over 107 bytes. On Linux and macOS a helper in a separate process group starts the browser in a group of its own. It watches the launcher and a pipe from `kova test`. Either ending stops the whole browser group, not just a launcher script. On Linux the helper also adopts and ends children that left the group. A byte asks it to stop normally; end of file without that byte means the runner died, even by SIGKILL, and the helper removes the run directory too. It empties the directory through a descriptor from the runner, not by following a path from the command line.
- **A page with a view alone, in macOS's WebKit,** is put far outside the screen and told not to look whether it is covered. Without a window, or covered, WebKit gives it no frames and slows its timers.

## `kova run`

`src/page_run.kova` builds the program as `kova build` does, into a temporary directory, keeps the files in memory and serves them with the server of the tests (`src/browser`), to a browser that the developer opens. Files of `web/` are read when they are asked for.

- **Loading an HTML page builds first.** One task builds and publishes in order, so two tabs don’t build at once. It releases dependency locks after each build. A failed build gives the tab a 500 with instructions to fix and reload, not the old program. Fetching an HTML file as data, as C does, doesn’t start another build.
- **The address has no secret,** as one is to be read, typed and bookmarked. Any page in that browser can guess it, and so what the browser says of a request decides (`Preview.admits`):
  - `Host` must be `127.0.0.1` or `localhost` with this port. Another site can have its name lead to 127.0.0.1, and would then be of one origin with these files, but its name is in `Host`.
  - `Sec-Fetch-Site` must be `same-origin` or `none`, which is an address typed or a bookmark. Even a navigation from another site is refused: it would start a build. Files are marked `Cross-Origin-Resource-Policy: same-origin` too.
  - An `Origin`, if sent, must match the address. Printing requires it. Control characters other than tabs and newlines are replaced before the text reaches the terminal.
  - Local clients such as `curl` need no fetch metadata or referrer. This relies on a modern browser sending fetch metadata; it doesn’t separate users of the same machine.
- **A path is opened folder by folder** (`package/page_files.kova`), without following links, so a link made while it runs leads nowhere.
- **What the page prints** is sent by a module, `.kova/run.mjs`, which the served `app.js` imports on its first line, so lines keep their numbers. A build has none of it. One request at a time keeps the order. The tests' page takes the console by the same code, `console.mjs`.

## A library for JavaScript

A package with `export js fn`s builds to `app.wasm`, `app.js` and `app.d.ts` (`src/js`, `src/build_javascript.kova`). What crosses is in [JavaScript](../javascript.md).

- **The wrappers are Kova.** The check notes what the exports say (`js::Library`). A build then checks the program again with one more file in each module that has an export or a handle: for each export an `export c fn` that takes numbers and addresses, makes text and lists of them, calls the function and gives its result back. So the C entries and their lowering serve JavaScript too, the optimiser sees through the wrapper, and a type can be named wherever it is visible. The files see `std`'s private names. The second check costs what the first did, in a build alone.
- **A handle moves even when its contents copy.** `own` takes the object at the C entry, but the wrapper passes plain data to a Kova call without `own`. A `c struct` crosses C by value, so its wrapper instead takes and returns addresses explicitly, as a waiting call does for every handle.
- **Text and arrays cross as one block of the heap** (`lib/std/javascript.kova`): the count, a gap to byte 8, the items. A list takes over the block it came in, with those eight bytes as its gap, so an `own` parameter is copied once, by JavaScript. The side that gets a block frees it.
- **A short text argument uses a buffer of the instance's.** A new array can cost more than the copy. Up to 64 UTF-16 code units, a loop copies ASCII and `TextEncoder.encodeInto` handles anything else, including lone surrogates. Three bytes per code unit always suffice. For longer text `TextEncoder.encode` gives the bytes at once: no scan for ASCII, no fixed limit on the buffer to guess.
- **The build takes the runtime from `os/browser/library.mjs`** and writes each export's checks and call. The signatures decide which parts to include: for example, no struct means no classes or loan checks, and no error means no slot for one. A user reads `app.js` while debugging, so even a release keeps the comments and a bundler makes it small.
- **An empty function starts the runtime.** In the root wrapper `jsGo` is the entry instead of `main`, so even a parameter called `main` keeps its meaning. `instantiate()` calls the usual WebAssembly `main` first. The module's own start function would run before JavaScript has the memory that `random` fills, which leaves the hash seed 0.
- **A call that waits is a task** of a group that never ends (`kova_sys_js_start`). Its wrapper copies its numbers and addresses to the heap, starts the task and gives that block's address. The task leaves the result there and tells JavaScript (`ended`), which reads it in a microtask of its own, outside the module, as reading frees memory. The alternative, a promise for the wrapper itself, would put its frame on the page's own stack in linear memory, where the next call overwrites it. The task starts in a microtask too, without a turn of the page.
- **JavaScript lends the objects** of such a call, and refuses what Kova's borrow check would (`$object.check_loans`). The task gets them by address, as a list of one that is never freed (`std::JsLoan`).
- **`tasks.mjs` and all this are in a library only if a function has `io`.**
- **Nothing is called after a throw.** A trap leaves the module half done, and it can't tell, so `app.js` refuses every later call, `free()` included.
- **A wrapper gives its own names a capital after a lowercase letter,** as `kovaRoom`, even the aliases it imports types by. No function, local, parameter, module or type of the package can have that spelling. In `app.js` a handle class is `$` and its number, distinct from the runtime's `$` words. Only its export has the struct's name. A method name is a property, not a binding. The types and errors use the same distinct parameter names. A binding illegal in a JavaScript module gets a trailing `$`, which no parameter in Kova has.
- **A page's code runs in few places, and before anything is taken.** Reading an array of strings can call a getter or a proxy, so its check gives a copy and comes first. Handles and arrays of numbers are known by what the browser keeps in them, not by `instanceof`, which a proxy or a changed prototype passes. A call from inside a call, by a changed `console.log`, is refused.
- A development build keeps the bytes of the module, which the [trace](build.md#wasm-trace) reads, and watches for objects that were never freed.

## Calls of JavaScript

`import js` names a module that the compiler makes of the package's `js.js` (`src/javascript`), so the checker, the optimiser and every message treat a call as one of Kova's.

- **`read.kova` finds the exports with their JSDoc,** and `lex.kova` skips all else. By the token before it a `/` divides or begins a regular expression; where that doesn't say, reading ends. Forms that aren't read are kept in the module as comments, from which the error at a use is made.
- **`module.kova` writes a Kova function for each,** on the line it has in `js.js`, so that a panic and its trace name that line. The function turns its arguments into 64-bit numbers and calls `std`'s private functions (`lib/std/javascript.kova`).
- **`script.kova` writes the other side into `app.js`:** a list of small functions, each of which reads those numbers from memory, calls `js.js` and writes the result. What is the same for all is text that `kova` ships (`os/browser/calls.mjs`), and is left out of an `app.js` that calls nothing. `tasks.mjs` lets a program's [tasks](#tasks) wait, as it does for a library with an export that waits.
- **With C, `app.js` gives the same calls to Emscripten through `Module.kovaPage`.** `app.c.js` has `tasks.mjs` and gives each call live views of its heap. A call back into C can grow it even before the result is written, and a result that is a view into that heap must be copied before Kova allocates. A wait for JavaScript gives it the table index of `kova_page_came`, as a suspension does for `kova_page_task` and `kova_page_turn`: no export keeps them in a program that needs none.
- **All calls go through one import, `kova_os_js_call`,** with the package's number and the function's. One import for each function would save nothing that shows beside the cost of leaving the module, and would need types in the object file and the linker.
- **A result that is no number stays with JavaScript until Kova has room.** The call gives its length, Kova allocates, and a second call copies it there. So JavaScript never allocates in Kova's memory, which might grow or panic in the middle of a call.
- **An object is a number in a table of JavaScript's.** A dropped handle's number is used again.
- **A promise and a stream are such numbers too,** which only the module of `js.js` sees. Kova asks for what came (`Js.settled`). If nothing has, JavaScript notes an address in the frame of the task, which waits by the way every task does, and is woken by the export `kova_page_came` with that address. So a result is made in Kova's memory only when a task takes it: an answer that comes too late never enters, and has no handle to let go.
- **An answer can continue the chain of tasks** in the time left of its 8 ms. `kova_page_came` gives JavaScript the next stack only if no other is on its way. A fresh 8 ms for each answer would keep a page from drawing in a loop of promises that are ready already; a message to the page for each costs a whole turn.
- **A program without a promise, stream or event queue has none of it,** in `app.js` or in the module, but for one comparison where a program with tasks looks for a deadlock.
- **`std::browser` is called the same way,** as package 1, with 0 the runtime's and the packages' `js.js` from 2 on. Its JavaScript is one file that `kova` ships (`os/browser/browser.mjs`), selected by the same `// if` lines as the rest of `app.js`. The 8 KB for elements stands there only for code that asks the page, uses an event queue or passes elements through `js.js`. It also has the check of the elements that a `js.js` takes and gives, whose module therefore imports `std::browser` itself.
- **Fetch uses the same promise and stream.** Only a program that reaches `browser::fetch` needs its part of `browser.mjs`. The answer gives the status and a stream number beside one block of text for the URL and headers. A download reads just one chunk ahead: a thousand could be the whole file. Even one can be the whole file, so at most 64 KiB crosses at once.

A call with a number takes 20 to 50 ns, a short text 0.1 to 0.4 µs either way. 10 KB of bytes take 0.2 to 0.5 µs to Kova, and to JavaScript 0.5 µs in Safari, 3 µs in Firefox and 6 to 8 µs in Chrome, where the browser's own new array is most of it.

A call of `std::browser` that changes an element takes 0.1 to 0.2 µs in Safari, 0.4 to 0.8 in Chrome and 0.8 to 1.2 in Firefox, much of it for its text. To make a row of a list, with text, an attribute and a class, takes 2 to 2.5 times what JavaScript takes for it: 1.0, 3.5 and 4.4 µs.

## Page events

A build includes the event code of `browser.mjs` only when `events_call` is reached. A queue and its views live in JavaScript. Each view holds the addresses of its messages and tests; only Kova reads them. `next` copies a listener's message and takes a send's. A view gives back the rest on drop, after removing its listeners and cancelling its timers. A panic skips drops, so the script ends every view too.

`send` and `next` wait as a stream does. The wake is a microtask, not an immediate call into the scheduler: the event may have fired inside a call from Kova. That microtask reads the address only if the task still waits. `send` and `next` ask `kova_page_running` for the task's number, by which the queue knows its readers. The only synchronous entry that runs the program's code is `kova_page_filter`, kept by the call that installs the test of `Listen.only`. It may run inside a call from a task, with JavaScript between, which can't be suspended: so it runs as the page's calls do, on no task's stack. It may also grow the memory, so the script makes its views of it anew before the call that it interrupted writes a result. A panic there must end the program explicitly: the browser catches a listener's exceptions and continues dispatch.

## Limits

What browsers refuse in one function (7,654,321 bytes of code, 50,000 locals) and a frame that can't fit the stack are `target-limit` errors that name the function.

## Running the compiler in a page

The [playground kit](../../tools/playground/README.md) builds a JavaScript library with a local dependency, not a browser port of the command. [Staging](../../tools/playground/stage.py) copies whole compiler modules and selected root files without editing them. The dependency uses bounded stack turns, plain table reads and no native host adapters. A dependency may contain a function that needs files; the target check rejects a call to it from the library. The exports are synchronous, so they use the main stack and need no JSPI.

A [session](../../src/session.kova) owns the target prefix and, for the page, the runtime, standard library objects and header tables. Check and Run each take a fresh ordered snapshot of named sources. Only the prefix moves back from the checked package, even after ordinary source errors. Losing it invalidates the session. Run publishes the required bodies and headers and uses the command's development settings, image writer and linker. Format only parses and verifies the rewrite. The command keeps its own lazy bodies, reuse and file I/O. The session skips type insertion and withholds fixes that need a second check of edited files. The small library includes vector methods because they need no explicit import.

Both links cap linear memory at 2,048 pages. This doesn't bound the browser's call stack: a trap retires the Worker. The adapter limits input to 64 KiB of UTF-8. Before copying out, the library limits messages and formatted text together to 256 KiB and a program to 4 MiB.
