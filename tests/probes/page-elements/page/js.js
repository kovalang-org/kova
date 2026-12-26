/** @param {Element} el @returns {string} */
export function html(el) { return el.outerHTML; }

const seen = new MutationObserver(() => {});

/** @param {Element} el */
export function watch(el) { seen.observe(el, { subtree: true, childList: true, attributes: true, characterData: true }); }

/** @returns {number} */
export function changes() { return seen.takeRecords().length; }

/** @param {HTMLElement} el */
export function press(el) { el.click(); }

/** @param {HTMLInputElement} el @returns {string} */
export function selection(el) { return `${el.selectionStart} to ${el.selectionEnd}`; }

/** @param {HTMLInputElement} el */
export function select(el) { el.setSelectionRange(1, 2); }

/** @returns {Element | null} */
export function active() { return document.activeElement; }

/** @param {string} kind @returns {HTMLCanvasElement} */
export function made(kind) { return kind === "null" ? null : kind === "text" ? "canvas" : document.createElement(kind); }

/** @param {HTMLCanvasElement | null} on @returns {number} */
export function width(on) { return on === null ? -1 : on.width; }

/** @returns {SVGElement} */
export function drawing() { return document.createElementNS("http://www.w3.org/2000/svg", "svg"); }

/** @returns {HTMLElement} */
export function framed() { return document.querySelector("iframe").contentDocument.body; }

/** @returns {boolean} */
export function ran() { return globalThis.ran === true; }

let messages = 0;

export function listen() { addEventListener("message", () => { messages += 1; }); }

/** @returns {number} */
export function heard() { return messages; }

/** @returns {number} */
export function entries() { return history.length; }
