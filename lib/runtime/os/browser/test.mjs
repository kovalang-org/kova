// The page of one test, whose address `kova test` made: `/SECRET/INDEX?seed=N`. It runs the program that the tests
// were built to, which runs test INDEX, gives `kova` what was printed and how that ended, and goes on to the page of the next
// test. Each test has a page of its own because a page keeps what a test left in it.

import { listen, listen_uncaught } from "./console.mjs";

const index = location.pathname.split("/").at(-1);
const query = new URLSearchParams(location.search);

// What the program's own `app.js` takes from here and leaves here.
export const test = {
    // `main`'s arguments.
    words: ["tests", index, query.get("seed")],
    // The message of its panic.
    panicked: undefined,
    // `main`'s result; none if it didn't return.
    status: undefined,
};

// Standard output and standard error.
const printed = ["", ""];

// What a program prints is what it writes to the console.
listen((stream, text) => { printed[stream] += `${text}\n`; });

// Without a window nobody answers these, and the page would stand still.
for (const name of ["alert", "confirm", "prompt"])
    globalThis[name] = () => { throw new Error(`nobody answers \`${name}\` in a test: give the page a function of its own for it`); };

// What nobody caught fails the test, as it would else be seen only in a browser's console; but not the trap that ends a
// program with C, once it has shown its panic.
let threw = false;
listen_uncaught((error) => {
    if (test.panicked !== undefined) return;
    threw = true;
    console.error("uncaught", error);
});

// Kept, as a browser may end an answer that nothing refers to.
let held;

export async function run() {
    // An answer that lasts as long as this page: by its end `kova` knows of a page that died. A page that was left may be
    // kept, to go back to, and gives it up itself.
    const left = new AbortController();
    addEventListener("pagehide", () => left.abort());
    held = await fetch(`open/${index}`, { signal: left.signal });
    try {
        await import("../app.js");
    } catch (error) {
        // It has shown its own panic.
        if (error?.name !== "Panic") console.error(error);
    }
    // A browser tells of a promise that nobody caught only once the code that ran is through: that is after the first of
    // these turns has been asked for, and before the second.
    for (let i = 0; i < 2; i++) await new Promise((turn) => setTimeout(turn));
    const [out, err, panicked] = [...printed, test.panicked ?? ""].map((text) => new TextEncoder().encode(text));
    const sizes = new URLSearchParams({ out: out.length, err: err.length });
    if (test.status !== undefined && !threw) sizes.set("status", test.status & 0xff);
    if (test.panicked !== undefined) sizes.set("panicked", "");
    const next = await (await fetch(`${index}?${sizes}`, { method: "POST", body: new Blob([out, err, panicked]) })).text();
    if (next !== "") location.replace(next);
}
