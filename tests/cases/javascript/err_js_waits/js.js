/** @returns {string} */
export async function plain() {}
/** @returns {Promise} */
export function bare() {}
/** @returns {Promise<string> | null} */
export function perhaps() {}
/** @returns {Promise<any>} */
export function whatever() {}
/** @param {Promise<string>} text */
export function given(text) {}

/** @returns {ReadableStream} */
export function lines() {}
/** @returns {ReadableStream<string | null>} */
export function gaps() {}
/** @returns {ReadableStream<void>} */
export function clicks() {}
/** @returns {ReadableStream<ReadableStream<string>>} */
export function streams() {}
/** @returns {ReadableStream<{ x: number }>} */
export function points() {}
/** @param {ReadableStream<string>} from */
export function read(from) {}
/** @returns {AsyncGenerator<string>} */
export function each() {}

/** @param {AbortSignal} signal */
export function no_wait(signal) {}
/** @param {AbortSignal} signal @param {string} url @returns {Promise<void>} */
export function first(signal, url) {}
/** @param {string} url @param {AbortSignal} [signal] @returns {Promise<void>} */
export function optional(url, signal) {}
/** @param {AbortSignal} signal @returns {ReadableStream<string>} */
export function feed(signal) {}

/** @typedef {ReadableStream<string>} Lines */
/** @returns {Lines} */
export function named() {}

/** @param {string} url @param {AbortSignal} signal @returns {Promise<string>} */
export async function load(url, signal) {}
/** @returns {ReadableStream<string>} */
export function messages() {}
