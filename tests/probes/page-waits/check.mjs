// Calls each function of the library `waits`, in node or on a page: `run(module)` with what app.js exports. It throws at
// the first thing that isn't so.
export async function run(library, { development, log = () => {} }) {
    const { instantiate, Store } = library;
    let count = 0;
    const show = (value) => value instanceof Error ? String(value) : typeof value === "bigint" ? `${value}n`
        : ArrayBuffer.isView(value) ? `${value.constructor.name} [${value}]` : JSON.stringify(value) ?? String(value);
    const is = (a, b, what = "") => {
        count++;
        if (show(a) !== show(b)) throw new Error(`${what}: ${show(a)}, and not ${show(b)}`);
    };
    // What `call` throws has this name, and a message that has `words`.
    const refuses = (call, name, words) => {
        let error;
        try { call(); } catch (caught) { error = caught; }
        is(error?.name, name, `${call} threw ${error}`);
        is(error.message.includes(words), true, `the message "${error.message}" has no "${words}"`);
        return error;
    };
    // The same of a promise.
    const fails = async (promise, name, words) => {
        is(promise instanceof Promise, true, "a promise");
        const error = await promise.then((value) => { throw new Error(`it gave ${show(value)}, and not ${name}`); }, (error) => error);
        refuses(() => { throw error; }, name, words);
        return error;
    };
    const after = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
    // What the console gets, for as long as `work` runs.
    const quiet = async (work) => {
        const said = [], own = { log: console.log, error: console.error };
        console.log = console.error = (text) => said.push(text);
        try { await work(); } finally { Object.assign(console, own); }
        return said.join("\n");
    };

    const lib = await instantiate();
    log("types");
    is(await lib.small(-128, 65535, -2147483648, 4294967295, -1, 4294967295), new Float64Array([-128, 65535, -2147483648, 4294967295, -1, 4294967295]));
    for (const [name, ...values] of [
        ["i8_back", -128, 127], ["u32_back", 0, 4294967295], ["i64_back", -(2n ** 63n), 2n ** 63n - 1n], ["u64_back", 2n ** 64n - 1n],
        ["f32_back", 0.5, Infinity], ["f64_back", 0.1, -0], ["bool_back", true, false], ["text_back", "", "ä€😀 ".repeat(9000)],
        ["bytes_back", new Uint8Array(), new Uint8Array([1, 255])], ["texts_back", [], ["", "ä", "b"]],
        ["maybe_i32", null, 0, -5], ["maybe_u64", null, 0n, 2n ** 64n - 1n], ["maybe_bool", null, true, false],
        ["maybe_text", null, "", "a"], ["maybe_numbers", null, new Float64Array(), new Float64Array([0.5, -1])],
    ]) {
        for (const value of values) is(await lib[name](value), value, name);
    }
    is(await lib.f64_back(NaN), NaN);
    is(await lib.sleep(1), undefined);
    await fails(lib.i8_back(128), "TypeError", "`x` is 128");
    await fails(lib.text_back(5), "TypeError", "`x`");
    for (const options of [undefined, null, {}, { signal: null }, { other: true }]) {
        is(await lib.sleep(1, options), undefined);
    }
    await fails(lib.sleep(1, { signal: {} }), "TypeError", "`options.signal` is an object of the class Object, and has to be an AbortSignal");
    const signal = AbortSignal.abort();
    await fails(lib.maybe_text({ signal }), "TypeError", "`x`");
    await fails(lib.maybe_text(null, { signal }), "AbortError", "");

    log("objects");
    // A getter can run page code, so read it once and before checking the object.
    const freed = lib.new_store();
    let reads = 0;
    await fails(lib.read_twice(freed, 1, { get signal() { reads++; freed.free(); return null; } }), "TypeError", "`store` can't be used");
    is(reads, 1);
    const store = lib.new_store();
    lib.note(store, "first");
    is(await lib.many(false, store, store, null), 2);
    is(await lib.many(true, null, store, lib.new_store()), 101);
    {
        // One that is read may be read by others, and nothing else.
        const reads = lib.read_twice(store, 100), more = lib.read_twice(store, 1);
        is(lib.notes(store), ["first"]);
        refuses(() => lib.note(store, "x"), "TypeError", "`store` is in use by a call of `read_twice` that hasn't ended");
        refuses(() => store.free(), "TypeError", "the object is in use by a call of `read_twice`");
        refuses(() => lib.finish(store), "TypeError", "`store` is in use");
        await fails(lib.note_later(store, "x"), "TypeError", "`store` is in use");
        is(await more, 6);
        refuses(() => store.free(), "TypeError", "in use");
        is(await reads, 6);
    }
    {
        // One that is changed is nobody else's meanwhile.
        const changes = lib.note_later(store, "second");
        refuses(() => lib.notes(store), "TypeError", "`store` is in use by a call of `note_later`");
        await fails(lib.read_twice(store, 1), "TypeError", "`store` is in use");
        await changes;
        is(lib.notes(store), ["first", "second"]);
    }
    {
        const kept = lib.note_all(store, ["a", "b"]);
        refuses(() => lib.notes(store), "TypeError", "`store` can't be used any more");
        const back = await kept;
        is(back instanceof Store, true);
        is(lib.notes(back), ["first", "second", "a", "b"]);
        // A wrong argument takes nothing.
        await fails(lib.note_all(back, 5), "TypeError", "`texts`");
        await fails(lib.note_all(back, [], { signal: AbortSignal.abort() }), "AbortError", "");
        is(lib.finish(back), 4);
    }

    log("several at once");
    {
        const one = lib.new_store();
        is((await Promise.all(Array.from({ length: 50 }, () => lib.count_up(one)))).sort((a, b) => a - b).join(), Array.from({ length: 50 }, (_, i) => i + 1).join());
        one.free();
        // They don't wait for each other.
        const order = [];
        await Promise.all([30, 10, 20].map((ms) => lib.sleep(ms).then(() => order.push(ms))));
        is(order, [10, 20, 30]);
        is(await lib.sum(300), 44850);
        // More than may run at once.
        is((await Promise.all(Array.from({ length: 2500 }, (_, i) => lib.text_back(`${i}`)))).every((text, i) => text === `${i}`), true);
        // A call starts after the tasks of those before it, or they would find no stack left.
        is((await Promise.all(Array.from({ length: 1000 }, () => lib.deep(3)))).every((n) => n === 27), true);
    }

    log("aborts");
    {
        const before = AbortSignal.abort(new Error("too late"));
        await fails(lib.stubborn(1, { signal: before }), "Error", "too late");
        // At once, before its task has begun.
        const at_once = new AbortController();
        const never = lib.late(2, { signal: at_once.signal });
        at_once.abort();
        await fails(never, "AbortError", "");
        // While it waits: it ends then, and not after its hour.
        const during = new AbortController();
        const long = lib.sleep(3_600_000, { signal: during.signal });
        await after(5);
        const reason = { any: "value" };
        during.abort(reason);
        is(await long.catch((error) => error === reason), true);
        // One signal for several calls, one of which has ended.
        const all = new AbortController(), options = { signal: all.signal };
        const ended = lib.sleep(1, options), held = lib.new_store();
        lib.note(held, "a");
        const waiting = [lib.sleep(3_600_000, options), lib.late(3_600_000, options), lib.stubborn(3_600_000, options), lib.read_twice(held, 3_600_000, options)];
        await ended;
        refuses(() => held.free(), "TypeError", "in use");
        all.abort();
        for (const promise of waiting) await fails(promise, "AbortError", "");
        held.free();
        await fails(lib.sleep(3_600_000, { signal: AbortSignal.timeout(5) }), "TimeoutError", "");
        is(await lib.stopped(options).catch((error) => error.name), "AbortError");
        is(await lib.stopped(), false);
        await fails(lib.compute({ signal: AbortSignal.timeout(20) }), "TimeoutError", "");
        await fails(lib.spin({ signal: AbortSignal.timeout(20) }), "TimeoutError", "");
        // The signal has let the calls go: nothing happens.
        const late = new AbortController();
        const given = await lib.late(2, { signal: late.signal });
        late.abort();
        given.free();
    }

    log("errors");
    {
        const other = lib.sleep(20);
        await fails(lib.late(3), "Trouble", "Trouble.Late{ after: 3 }");
        await Promise.all([fails(lib.late(1), "Trouble", "after: 1"), fails(lib.late(5), "Trouble", "after: 5"), lib.late(2).then((one) => one.free())]);
        await other;
    }

    log("a call from inside a call");
    {
        const own = console.log, inside = [];
        console.log = () => {
            try { lib.new_store(); } catch (error) { inside.push(error.message); }
            lib.sleep(1).catch((error) => inside.push(error.message));
        };
        try {
            await lib.say("from a task");
        } finally {
            console.log = own;
        }
        is(inside.map((message) => message.slice(0, 25)), Array(2).fill("the library runs just now"));
        // An abort from there ends a call that waits.
        const control = new AbortController();
        const long = fails(lib.sleep(3_600_000, { signal: control.signal }), "AbortError", "");
        await after(1);
        console.log = () => control.abort();
        try { await lib.say("abort"); } finally { console.log = own; }
        await long;
    }

    log("the page has turns");
    {
        // Calls that never wait, all made at once, leave room for a timer.
        let turns = 0;
        const ticks = setInterval(() => turns++, 1);
        const sums = await Promise.all(Array.from({ length: 100 }, () => lib.sum(200)));
        clearInterval(ticks);
        is(sums.every((sum) => sum === 19900), true);
        is(turns > 0, true, "turns");
    }

    log("panics");
    for (const [what, start] of Object.entries({
        "in a call": (one) => one.fail_later(5),
        "in a task of a call": (one) => one.fail_in_task(5),
        "in a plain call": async (one) => { await after(5); one.fail_now(5); },
        "as an object is dropped": async (one) => { const page = await one.open_page("bad"); page.free(); },
        "as an aborted call's object is dropped": async (one) => {
            const control = new AbortController();
            const page = one.open_page("bad", { signal: control.signal });
            control.abort();
            await page;
        },
    })) {
        const one = await instantiate(), held = one.new_store();
        one.note(held, "a");
        const said = await quiet(async () => {
            const others = [one.sleep(3_600_000), one.read_twice(held, 3_600_000), one.count_up(held), one.sum(200)];
            const words = what.includes("object") ? "a cleanup that fails" : "index 5";
            const first = fails(start(one), "Panic", words);
            const waiting = others.slice(0, 2).map((promise) => fails(promise, "Panic", words));
            for (const promise of others.slice(2)) promise.catch(() => {});
            const panic = await first;
            for (const other of await Promise.all(waiting)) is(other === panic, true, `${what}: one panic`);
            await fails(one.sleep(1), "Error", "this library has panicked");
            refuses(() => one.notes(held), "Error", "this library has panicked");
            held.free();
        });
        is(said.split("panic: ").length, 2, `${what}: told once: ${said}`);
        if (development && what === "in a call") {
            is(said.split("\n").slice(1).filter(Boolean).map((line) => /^  in (\w+) +src\/waits\.kova:\d+:\d+$/.exec(line)?.[1] ?? line), ["too_far", "fail_later"]);
        }
    }
    // Another instance goes on.
    is(await lib.text_back("still here"), "still here");

    log("a browser without a way to wait");
    {
        const own = WebAssembly.promising;
        WebAssembly.promising = undefined;
        try {
            const one = await instantiate(), held = one.new_store();
            one.note(held, "a");
            await fails(one.note_later(held, "b"), "Error", "`note_later` waits, which needs WebAssembly's JavaScript Promise Integration");
            is(one.notes(held), ["a"]);
            is(one.finish(held), 1);
        } finally {
            WebAssembly.promising = own;
        }
    }
    return count;
}
