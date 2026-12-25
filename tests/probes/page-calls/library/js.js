// What the page wants done while Kova waits for a function of this file.
let task = () => null;
export const during = (f) => { task = f; };

/** @returns {number} */
export function number() { return task(); }
/** @returns {number | null} */
export function maybe() { return task(); }
/** @returns {bigint} */
export function bigint() { return task(); }
/** @returns {boolean} */
export function boolean() { return task(); }
/** @returns {string} */
export function text() { return task(); }
/** @returns {string[]} */
export function texts() { return task(); }
/** @returns {Uint8Array} */
export function bytes() { return task(); }
/** @returns {number[]} */
export function numbers() { return task(); }
/** @returns {URL} */
export function object() { return task(); }
/** @throws */
export function declared() { task(); }

let held = [];
/** @returns {URL} */
export function one() { const url = new URL("https://example.org/"); held.push(new WeakRef(url)); return url; }
export const alive = async () => {
    await new Promise((done) => setTimeout(done, 10));
    gc();
    return held.filter((ref) => ref.deref()).length;
};
/** @param {Uint8Array} bytes @returns {Uint8Array} */
export function echo(bytes) { return bytes; }
/** @returns {number} @throws */
export function risky() { return task(); }
