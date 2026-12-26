import Crate from "./js/crate.js";

const seen = /[/\]}`]/g, half = (n) => n / 2 / 1; // Neither is read, and `export function no() {}` isn't one.

/** @param {number} a @param {number | null} b @returns {number} */
export function number(a, b) { return half(a) + (b ?? 0.25); }

/** @param {number} a @returns {number | null} */
export function positive(a) { return a > 0 ? a : undefined; }

/**
 * @param {bigint} a
 * @param {bigint | null} b
 * @returns {bigint}
 */
export function bigint(a, b) { return a + (b ?? 1n); }

/** @param {bigint} a @returns {bigint | null} */
export function odd(a) { return a & 1n ? a : null; }

/** @param {boolean} a @param {boolean | null} b @returns {boolean | null} */
export function boolean(a, b) { return b === null ? null : a !== b; }

/** @param {string} a @param {string | null} b @returns {string} */
export function text(a, b) { return `${a.replaceAll(seen, "-")}|${b}|${"\ud800"}`; }

/** @param {string} a @returns {string | null} */
export function first(a) { return a[0]; }

/** @param {string[]} a @param {string[] | null} b @returns {string[]} */
export function texts(a, b) { return [...a, `${b?.length}`].reverse(); }

/** @param {boolean} a @returns {string[] | null} */
export function some_texts(a) { return a ? [] : null; }

/** @param {Uint8Array} a @param {Uint8Array | null} b @returns {Uint8Array} */
export function bytes(a, b) { return b === null ? a.reverse() : new Uint8Array(20000).fill(b[0]).subarray(1); }

/** @param {number[]} a @returns {number[] | null} */
export function numbers(a) { return Array.isArray(a) && a.length ? a.map((x) => x * 2) : null; }

/**
 * @param {Int8Array} a @param {Int16Array} b @param {Int32Array} c @param {BigInt64Array} d
 * @param {Uint16Array} e @param {Uint32Array} f @param {BigUint64Array} g @param {Float32Array} h
 * @param {Float64Array} i @param {Uint8ClampedArray} j
 * @returns {string}
 */
export function arrays(a, b, c, d, e, f, g, h, i, j) {
    return [a, b, c, d, e, f, g, h, i, j].map((x) => `${x.constructor.name} ${x}`).join("; ");
}

/** @returns {Int16Array} */
export function i16s() { return Int16Array.of(-1, 2, -3); }
/** @returns {BigInt64Array} */
export function i64s() { return BigInt64Array.of(-1n, 2n ** 62n); }
/** @returns {Float32Array} */
export function f32s() { return Float32Array.of(0.5, -2); }

let live = 0;
const gone = new FinalizationRegistry(() => { live--; });

/** @param {string} value @returns {Crate} */
export function createCrate(value) { const box = new Crate(value); live++; gone.register(box); return box; }
/** @param {Crate} box @returns {string} */
export function valueOf(box) { return box.value; }
/** @param {Crate} a @param {Crate | null} b @returns {boolean} */
export function same(a, b) { return a === b; }
/** @param {Crate | null} box @returns {Crate | null} */
export function itself(box) { return box; }
/** @param {Crate} box @param {string} argument_1 */
export function rename(box, argument_1) { box.value = argument_1; }

/** @param {string} what @returns {number} @throws {RangeError} */
export function risky(what) {
    if (what === "range") throw new RangeError(`no ${what}`);
    if (what === "text") throw "only a text";
    if (what === "null") throw null;
    return what.length;
}

/** @throws */
export function fails() { throw new Error("on purpose"); }

export function nothing() { return "which nobody gets"; }

/** @param {string} match @param {string} fn @param {string} io @returns {string} */
export function words(match, fn, io) { return match + fn + io; }

/** @param {string} hostName @returns {URL} */
export function urlOf(hostName) { return new URL(`https://${hostName}/`); }
/** @param {URL} url @returns {string} */
export function href(url) { return url.href; }

/** @param {string} name @param {string} value */
export function show(name, value) { console.log(`${name}: ${value}`); }
