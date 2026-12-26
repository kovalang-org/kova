// What a page that `kova run` serves has before its `app.js`: what the page prints goes to the terminal too.

import { listen, listen_uncaught, shown } from "./console.mjs";

const printed = new URL("printed", import.meta.url);
let lines = [];
let sending = false;

const body = () => {
    const given = new Blob([JSON.stringify({ lines })], { type: "application/json" });
    lines = [];
    return given;
};

// One request at a time keeps the order, and what is printed meanwhile goes with the next.
async function send() {
    try {
        while (lines.length !== 0) await fetch(printed, { method: "POST", body: body() });
        sending = false;
    } catch {
        // Stop collecting output once the terminal is gone.
        lines = null;
    }
}

function show(stream, text) {
    if (!lines) return;
    lines.push({ is_error: stream === 1, text });
    if (!sending) {
        sending = true;
        queueMicrotask(send);
    }
}

let panicked = false;
listen((stream, text, print) => {
    print();
    panicked ||= stream === 1 && text.startsWith("panic: ");
    show(stream, text);
});
listen_uncaught((error) => {
    // The trap that ends a program with C once it has shown its panic.
    if (panicked && error instanceof WebAssembly.RuntimeError) return;
    show(1, `uncaught ${shown(error)}`);
});
addEventListener("pagehide", () => { if (lines?.length) navigator.sendBeacon(printed, body()); });
