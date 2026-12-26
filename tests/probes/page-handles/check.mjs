import { instantiate, Row } from "./app.js";

export async function run(kind) {
    function is(actual, expected) {
        if (actual !== expected) throw new Error(`${kind}: got ${actual}, expected ${expected}`);
    }
    async function refuses(call, message) {
        try { await call(); } catch (error) {
            if (error instanceof TypeError && error.message.includes(message)) return;
            throw error;
        }
        throw new Error(`${kind}: ${call} succeeded`);
    }

    let memory;
    const start = WebAssembly.instantiate;
    WebAssembly.instantiate = async (...args) => {
        const made = await start.apply(WebAssembly, args);
        memory = made.exports.memory;
        return made;
    };
    const lib = await instantiate().finally(() => { WebAssembly.instantiate = start; });
    const gone = "it was freed, or given to a function that keeps it";
    const step = kind === "empty" ? 0 : 1;
    const freed = lib.new_row();
    freed.free();
    if (Symbol.dispose) freed[Symbol.dispose]();
    let row = lib.new_row();
    for (const suffix of ["", "_later"]) {
        const call = (name, ...args) => lib[name + suffix](...args);
        is(row instanceof Row, true);
        is(await call("maybe", null), false);
        is(await call("maybe", row), true);
        is(await call("pass", null), null);
        // Neither a bad second argument nor an alias takes the first handle.
        await refuses(() => call("pair", row, freed), gone);
        await refuses(() => call("pair", row, row), "are the same object");
        const before = await call("read", row);
        await call("update", row);
        const next = call("pass", row);
        await refuses(() => lib.read(row), gone);
        await refuses(() => call("consume", row), gone);
        row.free();
        row.free();
        row = await next;
        is(lib.read(row), before + step);
    }
    is(await lib.consume_later(row), 17 + 2 * step);
    await refuses(() => lib.consume(row), gone);
    const required = await lib.require_row(lib.new_row());
    is(lib.read(required), 17);
    required.free();
    is(await lib.require_row(null).then(() => "success", e => e.name), "Trouble");
    const other = await lib.pair_later(lib.new_row(), lib.new_row());
    lib.consume(other);
    await refuses(() => lib.consume(other), gone);
    await refuses(() => lib.consume_later(freed), gone);

    // A leak of one small handle per call takes over 80,000 calls to grow the heap.
    async function work(count) {
        for (let i = 0; i < count; i++) {
            lib.consume(lib.pass(lib.new_row()));
            await lib.consume_later(await lib.pass_later(lib.new_row()));
        }
    }
    await work(1000);
    const bytes = memory.buffer.byteLength;
    await work(100000);
    is(memory.buffer.byteLength, bytes);
    return bytes;
}
