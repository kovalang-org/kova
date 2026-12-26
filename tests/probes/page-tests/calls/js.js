import { mark } from "./js/mark.js";

export function leave() {
    location.href = "about:blank";
}

// What an earlier test stored, and stores something.
/** @returns {string} */
export function stored() {
    const found = [localStorage.getItem("a"), sessionStorage.getItem("a"), document.cookie].join(" ");
    localStorage.setItem("a", "local");
    sessionStorage.setItem("a", "session");
    document.cookie = "a=cookie";
    return found;
}

export function reject() {
    Promise.reject(new RangeError("caught by nobody"));
}

export function ask() {
    alert("anybody there?");
}

/** @returns {number} */
export function marks() {
    return mark();
}

/** @param {string} text */
export function log(text) {
    console.log(text, { of: "js.js" });
}

export function fail() {
    throw new RangeError("from js.js");
}

/** @param {string} text @returns {ReadableStream<string>} */
export function breaks(text) {
    return new ReadableStream({
        start(out) {
            out.enqueue(text);
            setTimeout(() => out.error(new RangeError("caught by Kova")), 1);
        },
    });
}

/** @returns {Promise<number>} */
export async function refuses() {
    throw new RangeError("caught by Kova too");
}

export function later() {
    setTimeout(() => document.body.dispatchEvent(new Event("later")), 0);
}

export function type_input() {
    document.querySelector("input").dispatchEvent(new Event("input"));
}
