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

## Limits

What browsers refuse in one function (7,654,321 bytes of code, 50,000 locals) and a frame that can't fit the stack are `target-limit` errors that name the function. Structs by value and variable arguments in calls of C aren't built yet, and say so.
