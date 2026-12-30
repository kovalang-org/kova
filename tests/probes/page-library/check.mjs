// Calls each function of the library `table`, in node or on a page: `run(module)` with what app.js exports. It throws
// at the first thing that isn't so.
export async function run(library, { development, log = () => {} }) {
    const { instantiate, Counter, Square } = library;
    let count = 0;
    const is = (a, b, what = "") => {
        count++;
        if (!same(a, b)) throw new Error(`${what}: ${show(a)}, and not ${show(b)}`);
    };
    // `call` throws an error with this name, and a message that has `words`.
    const throws = (call, name, words) => {
        let error;
        try {
            call();
        } catch (caught) {
            error = caught;
        }
        is(error?.name, name, `${call} threw ${error}`);
        is(error.message.includes(words), true, `the message "${error.message}" has no "${words}"`);
        return error;
    };
    is(Object.keys(library).sort(), ["Counter", "Square", "instantiate"]);
    const table = await instantiate();

    // Numbers, at both ends of each type, and what is none of it.
    const integers = {
        u8: [0, 255], i8: [-128, 127], u16: [0, 65535], i16: [-32768, 32767], u32: [0, 4294967295],
        i32: [-2147483648, 2147483647], usize: [0, 4294967295], isize: [-2147483648, 2147483647],
        u64: [0n, 18446744073709551615n], i64: [-9223372036854775808n, 9223372036854775807n],
    };
    for (const [name, [low, high]] of Object.entries(integers)) {
        const back = table[`${name}_back`];
        const one = typeof low === "bigint" ? 1n : 1;
        for (const x of [low, high, one]) is(back(x), x, name);
        throws(() => back(low - one), "TypeError", "`x`");
        throws(() => back(high + one), "TypeError", "`x`");
        throws(() => back(typeof one === "bigint" ? 1 : 1n), "TypeError", "`x`");
        throws(() => back("1"), "TypeError", "`x`");
        throws(() => back(), "TypeError", "`x`");
        throws(() => back(null), "TypeError", "`x`");
    }
    throws(() => table.i32_back(1.5), "TypeError", "`x`");
    throws(() => table.u8_back(NaN), "TypeError", "`x`");
    for (const x of [0, -0, 0.1, NaN, Infinity, 2 ** 53]) is(table.f64_back(x), x, "f64");
    is(table.f32_back(0.1), Math.fround(0.1));
    throws(() => table.f64_back("1"), "TypeError", "`x`");
    is(table.bool_back(true), true);
    is(table.bool_back(false), false);
    throws(() => table.bool_back(1), "TypeError", "`x`");

    is(table.has_digit("a1"), true);
    is(table.has_digit("a"), false);

    // Text.
    const long = "ä€😀 ".repeat(30_000);
    for (const text of ["", "a", "\0", "\uFEFFmark", "ä€😀", long]) {
        is(table.text_back(text), text, "text");
        is(table.text_kept(text), `${text}!`, "own text");
        is(table.maybe_text(text), text, "?String");
    }
    // At either end of the short copy, including the most bytes that fit and a non-ASCII last character.
    for (const n of [1, 63, 64, 65]) {
        is(table.text_back("€".repeat(n)), "€".repeat(n));
        const prefix = "x".repeat(n - 1);
        for (const last of ["z", "ä", "€", "😀", "\uD800", "\uDC00"]) {
            const text = prefix + last;
            const encoded = new TextEncoder().encode(text);
            is(table.text_back(text), new TextDecoder().decode(encoded));
            is(table.maybe_length(text), BigInt(encoded.length));
        }
    }
    throws(() => table.text_back(5), "TypeError", "`x`");
    throws(() => table.text_back(null), "TypeError", "`x`");

    // Null.
    for (const [name, x] of Object.entries({
        u8: 255, u32: 4294967295, i64: -1n, u64: 18446744073709551615n, f32: 0.5, f64: 0.1, bool: false, text: "",
        bytes: new Uint8Array(), texts: [],
    })) {
        const back = table[`maybe_${name}`];
        is(back(x), x, `?${name}`);
        is(back(null), null, `?${name}`);
        is(back(undefined), null, `?${name}`);
    }
    is(table.maybe_bool(true), true);
    throws(() => table.maybe_u8(256), "TypeError", "`x`");
    throws(() => table.maybe_text(5), "TypeError", "`x`");

    // Arrays.
    const arrays = {
        bytes: Uint8Array, i8s: Int8Array, u16s: Uint16Array, i16s: Int16Array, u32s: Uint32Array, i32s: Int32Array,
        usizes: Uint32Array, isizes: Int32Array, u64s: BigUint64Array, i64s: BigInt64Array, f32s: Float32Array,
        f64s: Float64Array,
    };
    for (const [name, Type] of Object.entries(arrays)) {
        const back = table[`${name}_back`];
        const values = name.includes("64") && !name.startsWith("f") ? [1n, -1n, 0n] : [1, -1, 0.5];
        // A part of another array too, which starts anywhere.
        for (const x of [new Type(), Type.from(values), Type.from(values).subarray(1), new Type(100_000).fill(values[0])]) {
            const y = back(x);
            is(y, x, name);
            is(y.buffer !== x.buffer && y.buffer.byteLength === y.byteLength, true, `${name}: a copy`);
        }
        throws(() => back(values), "TypeError", Type.name);
        throws(() => back(new DataView(new ArrayBuffer(8))), "TypeError", Type.name);
        throws(() => back(null), "TypeError", "`x`");
    }
    is(table.bytes_kept(new Uint8Array([7]), 1000).length, 1001);
    is(table.bytes_kept(new Uint8Array(), 0).length, 0);
    is(table.doubles_kept(new Float64Array([1])), new Float64Array([1, 0.5]));
    for (const texts of [[], [""], ["a", "", "ä€😀"], new Array(5000).fill("text")]) {
        is(table.texts_back(texts), texts, "texts");
        is(table.texts_kept(texts), [...texts, "last"], "own texts");
    }
    throws(() => table.texts_back("text"), "TypeError", "`x`");
    throws(() => table.texts_back(["a", 5]), "TypeError", "`x[1]`");
    throws(() => table.texts_back(new Array(1)), "TypeError", "`x[0]`");

    // Handles.
    const counter = table.new_counter(5);
    is(counter instanceof Counter, true);
    is(Counter.name, "Counter");
    is(table.count(counter), 5);
    table.add(counter, 2, "two");
    is(table.count(counter), 7);
    is(table.count_or(counter, 1), 7);
    is(table.count_or(null, 1), 1);
    is(table.maybe_counter(false), null);
    const other = table.maybe_counter(true);
    is(table.count(other), 0);
    is(table.same(counter, counter), true);
    throws(() => table.move_into(counter, counter), "TypeError", "`from`");
    is(table.count(counter), 7);
    table.move_into(counter, other);
    throws(() => table.count(other), "TypeError", "`counter`");
    other.free();
    is(table.finish(counter), ["two"]);
    throws(() => table.finish(counter), "TypeError", "`counter`");
    throws(() => table.count(counter), "TypeError", "`counter`");
    const freed = table.new_counter(1);
    freed.free();
    freed.free();
    throws(() => table.count(freed), "TypeError", "freed");
    if (Symbol.dispose) {
        const disposed = table.new_counter(1);
        disposed[Symbol.dispose]();
        throws(() => table.count(disposed), "TypeError", "freed");
    }
    is(table.finish_maybe(null), 0);
    is(table.finish_maybe(table.new_counter(3)), 3);
    throws(() => new Counter(), "TypeError", "Counter");
    const square = table.square(3);
    is(table.area(square), 9);
    throws(() => table.count(square), "TypeError", "Counter");
    throws(() => table.count({}), "TypeError", "Counter");
    throws(() => table.count(null), "TypeError", "Counter");

    // What passes `instanceof` and isn't an object of the library's, or not of that class.
    const real = table.new_counter(1);
    throws(() => table.count(new Proxy(real, {})), "TypeError", "proxy");
    throws(() => table.count(Object.create(Counter.prototype)), "TypeError", "`counter`");
    throws(() => table.count(Object.setPrototypeOf(table.square(1), Counter.prototype)), "TypeError", "`counter`");
    throws(() => table.bytes_back(Object.create(Uint8Array.prototype)), "TypeError", "Uint8Array");
    throws(() => table.bytes_back(new Proxy(new Uint8Array(1), {})), "TypeError", "Uint8Array");
    // An array whose memory is gone, and those that don't say what they are.
    const sent = new Uint8Array(8);
    structuredClone(sent.buffer, { transfer: [sent.buffer] });
    throws(() => table.bytes_back(sent), "TypeError", "given away");
    const lies = Object.defineProperty(new Uint8Array([1, 2]), "length", { value: 1_000_000 });
    is(table.bytes_back(lies), new Uint8Array([1, 2]));
    is(table.bytes_back(new (class extends Uint8Array {})([1, 2])), new Uint8Array([1, 2]));
    if (globalThis.SharedArrayBuffer) {
        is(table.u16s_back(new Uint16Array(new SharedArrayBuffer(6), 2)), new Uint16Array(2));
    }
    // Reading an argument runs code that frees another, or fails: nothing is taken before that is over.
    const texts = ["a", "b"];
    Object.defineProperty(texts, 1, { get() { real.free(); return "b"; } });
    throws(() => table.add_all(real, texts), "TypeError", "freed");
    const held = table.new_counter(1);
    Object.defineProperty(texts, 1, { get() { throw new RangeError("no"); } });
    throws(() => table.add_all(held, texts), "RangeError", "no");
    let reads = 0;
    Object.defineProperty(texts, 1, { get: () => reads++ ? 5 : "b" });
    table.add_all(held, texts);
    is(table.finish(held), ["a", "b"]);
    // What stands in for a function of the browser's calls the library while it runs.
    const { decode } = TextDecoder.prototype;
    const busy = table.new_counter(1);
    let nested;
    TextDecoder.prototype.decode = function (...given) {
        TextDecoder.prototype.decode = decode;
        try {
            busy.free();
        } catch (caught) {
            nested = caught;
        }
        return this.decode(...given);
    };
    is(table.text_back("a"), "a");
    is(nested?.message.includes("while it runs"), true, `${nested}`);
    is(table.count(busy), 1);

    // An argument that is refused takes none of the others.
    const kept = table.new_counter(4);
    const into = table.new_counter(1);
    throws(() => table.move_into(null, kept), "TypeError", "`to`");
    throws(() => table.move_into(into, null), "TypeError", "`from`");
    is(table.count(kept), 4);
    square.free();
    into.free();

    // Errors.
    is(table.check("a"), undefined);
    throws(() => table.check(""), "Trouble", "Empty");
    is(table.length("four"), 4);
    throws(() => table.length("sixsix"), "Trouble", "6");
    is(table.maybe_length("none"), null);
    is(table.maybe_length("a"), 1n);
    throws(() => table.maybe_length(""), "Trouble", "Empty");
    is(table.is_long("sixsix"), true);
    is(table.is_long("a"), false);
    throws(() => table.is_long(""), "Trouble", "Empty");
    is(table.parsed("ff00"), new Uint8Array([255, 0]));
    throws(() => table.parsed("x"), "DecodeError", "");
    is(table.count(table.counter_of("abc")), 3);
    throws(() => table.counter_of(""), "Trouble", "Empty");
    is(table.maybe_counter_of("a"), null);
    throws(() => table.maybe_counter_of(""), "Trouble", "Empty");
    is(table.words("a b"), ["a", "b"]);
    throws(() => table.words(""), "Trouble", "Empty");
    is(table.delete(1, 2, 4), 7);
    is(table.new(true), true);
    is(table.deep(100), 100);

    // Two at once, each with its own.
    const second = await instantiate();
    throws(() => second.count(kept), "TypeError", "`counter`");
    const theirs = second.new_counter(1);

    // A panic ends one of them, and says why.
    const wrote = [];
    const error = console.error;
    console.error = (...words) => wrote.push(words.join(" "));
    try {
        const panic = throws(() => table.at(3), "Panic", "out of range");
        is(panic.message, "index 3 is out of range for a length of 3 at src/table.kova:318:17");
        is(wrote.length, 1);
        is(wrote[0].includes(`panic: ${panic.message}`), true);
        is(wrote[0].includes("in at"), development, wrote[0]);
        is(wrote[0].includes("kovaCall_"), false, wrote[0]);
        log(wrote[0]);
        throws(() => table.at(0), "Error", "panicked");
        kept.free();
        is(second.count(theirs), 1);
        is(second.at(2), 3);
        throws(() => second.deep(100_000_000), "Panic", "");
        throws(() => second.at(2), "Error", "panicked");
        const overflow = await instantiate();
        const full = overflow.new_counter(0xffffffff);
        const failure = throws(() => overflow.add(full, 1, "one"), "Panic", "integer overflow");
        is(failure.message, "integer overflow at src/table.kova:232:19");
    } finally {
        console.error = error;
    }
    is((await instantiate()).at(0), 1);

    // Nothing is left behind: the memory grows no more.
    const start = WebAssembly.instantiate;
    let memory;
    WebAssembly.instantiate = async (...given) => {
        const made = await start.apply(WebAssembly, given);
        memory = made.exports.memory;
        return made;
    };
    const third = await instantiate();
    WebAssembly.instantiate = start;
    const text = "x".repeat(50_000);
    const work = () => {
        for (let i = 0; i < 200; i++) {
            third.text_back(text);
            third.maybe_text(text);
            third.texts_back([text]);
            third.texts_kept([text]);
            third.bytes_back(new Uint8Array(50_000));
            third.maybe_bytes(new Uint8Array(50_000));
            const holder = third.new_counter(1);
            third.add(holder, 1, text);
            if (i % 2) third.finish(holder);
            else holder.free();
            throws(() => third.failed(text), "Told", "xxx");
        }
    };
    work();
    const { byteLength } = memory.buffer;
    work();
    is(memory.buffer.byteLength, byteLength, "the memory's size");

    // An object that is forgotten, if the page was told to let this code collect.
    if (globalThis.gc) {
        const warned = [];
        const warn = console.warn;
        console.warn = (text) => warned.push(text);
        const fourth = await instantiate();
        (() => { fourth.new_counter(1); fourth.square(1).free(); })();
        for (let i = 0; i < 10 && warned.length === 0; i++) {
            await new Promise((done) => setTimeout(done, 10));
            gc();
        }
        console.warn = warn;
        is(warned.length, development ? 1 : 0, "warnings");
        if (development) is(warned[0].includes("Counter"), true, warned[0]);
    }
    return `${count} checks`;
}

function same(a, b) {
    if (ArrayBuffer.isView(a) || Array.isArray(a)) {
        return a.constructor === b?.constructor && a.length === b.length && a.every((x, i) => Object.is(x, b[i]));
    }
    return Object.is(a, b);
}

function show(x) {
    const text = typeof x === "bigint" ? `${x}n` : Array.isArray(x) ? `[${x}]` : `${x}`;
    return text.length > 100 ? `${text.slice(0, 100)}…` : text;
}
