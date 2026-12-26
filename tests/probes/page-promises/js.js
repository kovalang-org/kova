// What the probe calls: promises and streams that come soon, late, never, wrong or broken.

/** @param {string} line */
export function show(line) { globalThis.said.push(line); }

const later = (ms, value) => new Promise((resolve) => setTimeout(resolve, ms, value));

/** @param {string} text @returns {Promise<string>} */
export async function soon(text) { return text; }

/** @param {number} ms @param {string} text @returns {Promise<string>} */
export function after(ms, text) {
    most = Math.max(most, ++waiting);
    return later(ms, text).finally(() => { waiting--; });
}
let waiting = 0, most = 0;

/** @returns {number} */
export function most_waiting() { return most; }

/** @returns {Promise<Float64Array>} */
export async function no_bytes() { return new Float64Array(); }

/** @returns {Promise<void>} */
export function nothing() { return later(1); }

// Without a `@returns` it gives a promise of nothing.
export async function quiet() {}

/** @param {boolean} is @returns {Promise<string | null>} */
export async function maybe(is) { return is ? "here" : undefined; }

/** @returns {Promise<Uint8Array>} */
export async function bytes() { await later(1); return new Uint8Array(100000).fill(7); }

/** @returns {Promise<string[]>} */
export async function texts() { return ["a", "", "é"]; }

/** @returns {Promise<void>} */
export async function rejects() { await later(1); throw new RangeError("not today"); }

/** @returns {Promise<void>} */
export function throws() { throw new TypeError("before any promise"); }

/** @returns {Promise<bigint>} */
export function rejects_oddly() { return Promise.reject(undefined); }

/** @returns {Promise<number>} */
export async function wrong_value() { await later(1); return "7"; }

/** @returns {Promise<number>} */
export function no_promise() {}

// ── Signals ──
let aborted = [];
let kept;

/** @param {AbortSignal} signal @returns {Promise<string>} */
export function with_signal(signal) {
    kept = signal;
    return new Promise((resolve, reject) => {
        signal.addEventListener("abort", () => { aborted.push(signal.reason.name); reject(signal.reason); });
    });
}

/** @param {string} text @param {AbortSignal | null} signal @returns {Promise<string>} */
export function quick_signal(text, signal) {
    kept = signal;
    signal.addEventListener("abort", () => aborted.push("too late"));
    return later(1, text);
}

/** @returns {string} */
export function aborts() {
    const all = `${aborted.join(",")}; ${kept?.aborted}`;
    aborted = [];
    return all;
}

// ── A handle that comes too late ──
let made = 0;
const gone = new FinalizationRegistry(() => { made--; });
export class Large { constructor() { made++; gone.register(this); } room = new Uint8Array(1 << 20); }

/** @param {number} ms @returns {Promise<Large>} */
export async function large(ms) { await later(ms); return new Large(); }

/** @returns {Promise<number>} */
export async function left() {
    if (!globalThis.gc) return 0;
    for (let i = 0; i < 50 && made > 0; i++) { gc(); await later(5); }
    return made;
}

// ── Streams ──
let cancelled = [];

/** @param {number} count @returns {ReadableStream<number>} */
export function numbers(count) {
    let i = 0;
    return new ReadableStream({
        pull(out) { if (i === count) out.close(); else out.enqueue(i++); },
        cancel() { cancelled.push(`numbers at ${i < 2000 ? "most 2000" : "more"}`); },
    });
}

/** @param {number} ms @param {number} count @returns {ReadableStream<string>} */
export function slowly(ms, count) {
    let i = 0, timer;
    return new ReadableStream({
        start(out) {
            timer = setInterval(() => {
                if (i === count) { clearInterval(timer); out.close(); } else out.enqueue(`tick ${i++}`);
            }, ms);
        },
        cancel() { clearInterval(timer); cancelled.push("slowly"); },
    });
}

// Many in one turn, and an error in a later one.
/** @param {number} count @returns {ReadableStream<string>} */
export function floods(count) {
    return new ReadableStream({
        start(out) {
            for (let i = 0; i < count; i++) out.enqueue(`${i}`);
            setTimeout(() => out.error(new Error("the connection was lost")), 20);
        },
    });
}

/** @param {string} what @returns {ReadableStream<string>} */
export function odd(what) {
    if (what === "locked") { const s = new ReadableStream(); s.getReader(); return s; }
    if (what === "none") return null;
    return new ReadableStream({ start(out) { out.enqueue("fine"); out.enqueue(what === "null" ? null : 5); } });
}

/** @param {boolean} is @returns {ReadableStream<Uint8Array> | null} */
export function body(is) { return is ? new Response("some bytes").body : null; }

/** @returns {ReadableStream<bigint>} */
export function longs() { return new ReadableStream({ start(out) { out.enqueue(-(2n ** 63n)); } }); }

/** @param {number} ms @returns {Promise<ReadableStream<Large>>} */
export async function opens(ms) {
    await later(ms);
    let i = 0;
    return new ReadableStream({
        pull(out) { if (i++ === 3) out.close(); else out.enqueue(new Large()); },
        cancel() { cancelled.push("opened"); throw new Error("nobody hears this"); },
    }, { highWaterMark: 0 });
}

/** @returns {string} */
export function cancels() { const all = cancelled.join(","); cancelled = []; return all; }

/** @returns {string} */
export function mode() { return globalThis.mode; }
/** @returns {number} */
export function clock() { return performance.now(); }

/** @param {string} name @returns {Promise<void>} */
export async function refuse(name) { throw new DOMException("from JavaScript", name); }

/** @returns {ReadableStream<string>} */
export function broken() {
    return new ReadableStream({
        start(out) { out.enqueue("first"); },
        pull(out) { out.error(new DOMException("from JavaScript", "AbortError")); },
    });
}
