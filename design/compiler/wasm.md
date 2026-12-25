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

## Calls of C

- **How a struct travels follows from what it holds alone** (`abi/wasm32.kova`), as Clang has it. One that is exactly one number, through any nesting, arrays of one item and unions, travels as that number. One that holds nothing is no parameter. Every other travels by the address of a copy that the callee may change, and as a result into memory whose address the caller passes first. There is no register to choose, so the plan of a call has no placement for this target.
- **The graph names a struct by its address on either side.** So a struct that comes as a number gets a place in the function's frame, where it is stored first.
- **Variable arguments** stand in one block of the caller's frame, each at a multiple of its own size, and the block's address is the last argument, 0 without any.
- `tools/c_record_fuzz.py` compares random structs and variable arguments, both ways and through pointers, with what `emcc` compiles.

## A program with C

- **Emscripten links it.** `kova` writes its one object and gives it to the user's `emcc`, with the package's C, `std`'s C and the runtime, all compiled by that `emcc` from source, as for another Linux. `kova` ships and fetches nothing of Emscripten's. The result is one script with the module in it, since a program is one file here too; a file that a user's `EMCC_CFLAGS` makes `emcc` write beside it is an error.
- **`--fatal-warnings` always:** without it, a C function used with other types than its definition's is a warning, and the call traps when it is reached.
- **`mimalloc` for the heap.** Kova takes a block whose size is a multiple of 16 to start at one, as in every 64-bit C library. Emscripten's default heap gives multiples of 8.
- **The runtime prints, reads clocks and takes entropy through Emscripten's C library** (`os/browser/system.h`), not through JavaScript of its own, so that what C and Kova print stands in one order.
- **A panic, and `exit` in C, end the whole program,** also in a call by the page while the program waits, where Emscripten's own `exit` and a trap end that call alone: `main` doesn't go on. After a panic, listeners that C gave the page are still called. The panic's message is printed, with its place, but no [trace](build.md#wasm-trace): the module is Emscripten's, and has no map of Kova's calls.
- **C libraries** (`[c] libs`) are the user's, built by `emcc`, and `EMCC_CFLAGS=-L…` says where they are. `LIBRARY_PATH` names this machine's, and `emcc` doesn't read it.
- **C waits as on a desktop** (`os/browser/emscripten.h`, `emscripten.js`). `emscripten_sleep` and `nanosleep` are the runtime's, and suspend the program through the browser's JavaScript Promise Integration. raylib's ordinary loop ends each frame in one or both, so a game needs no other loop for a page. Only `main` waits so far: C that the page calls meanwhile, as for sound, runs below `main`'s frames on the same stack and may not wait itself. Emscripten's own functions that suspend C, and `EM_ASYNC_JS`, are errors at the link. A sleep of up to 16 ms ends at the next frame, because by a timer a loop of 60 frames a second would miss every other one.

## A library for JavaScript

A package with `export js fn`s builds to `app.wasm`, `app.js` and `app.d.ts` (`src/js`, `src/build_javascript.kova`). What crosses is in [JavaScript](../javascript.md).

- **The wrappers are Kova.** The check notes what the exports say (`js::Library`). A build then checks the program again with one more file in each module that has an export or a handle: for each export an `export c fn` that takes numbers and addresses, makes text and lists of them, calls the function and gives its result back. So the C entries and their lowering serve JavaScript too, the optimiser sees through the wrapper, and a type can be named wherever it is visible. The files see `std`'s private names. The second check costs what the first did, in a build alone.
- **Text and arrays cross as one block of the heap** (`lib/std/javascript.kova`): the count, a gap to byte 8, the items. A list takes over the block it came in, with those eight bytes as its gap, so an `own` parameter is copied once, by JavaScript. The side that gets a block frees it.
- **Everything that is the same for all libraries is text that `kova` ships** (`os/browser/library.mjs`): loading, copying, checks, handles, panics. For an export the build writes its checks and its call, and nothing else. A user reads this file while debugging, so it is written to be read, and a bundler makes it small.
- **An empty `main` starts the runtime,** and `instantiate()` calls it first. The module's own start function would run before JavaScript has the memory that `random` fills, which leaves the hash seed 0.
- **Nothing is called after a throw.** A trap leaves the module half done, and it can't tell, so `app.js` refuses every later call, `free()` included.
- **An own name in `app.js` starts with `$`,** and one in a wrapper has a capital, as `kovaRoom`, which the checker allows there alone. So no parameter, function or struct of the package's can have it.
- **A page's code runs in few places, and before anything is taken.** Reading an array of strings can call a getter or a proxy, so its check gives a copy and comes first. Handles and arrays of numbers are known by what the browser keeps in them, not by `instanceof`, which a proxy or a changed prototype passes. A call from inside a call, by a changed `console.log`, is refused.
- A development build keeps the bytes of the module, which the [trace](build.md#wasm-trace) reads, and watches for objects that were never freed.

## Limits

What browsers refuse in one function (7,654,321 bytes of code, 50,000 locals) and a frame that can't fit the stack are `target-limit` errors that name the function.
