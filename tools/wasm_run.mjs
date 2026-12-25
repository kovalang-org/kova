// Runs a module that Kova made for `browser-wasm`, in node, as its native program would run:
//
//   node tools/wasm_run.mjs MODULE [ARG...]
//
// `main`'s result is the exit status, streams 2 and 3 are standard error, stream 4 names a file for the message of a
// panic, and a call that throws, as a panic does, ends the process by SIGABRT. `KOVA_INTERNAL_RUNNER` takes this
// command for `kova run` and `kova test`.
//
// Of a program with C the module is in a script, which Emscripten wrote: it does all this by itself, but for a
// panic's trace, as the module that Emscripten links has no source map of Kova's calls.
//
// A program that waits needs `node --experimental-wasm-jspi`, before node 25.
//
// `Instance` is also what a test's page has of it: nothing outside `main` here needs node.

import { Tasks } from "../lib/runtime/os/browser/tasks.mjs";

// An instance as the runtime expects one (`lib/runtime/os/browser/system.h`): its functions, and no call into it once
// one has thrown. `write` gets each piece of text as a stream's number and bytes that hold until it returns.
export class Instance {
    #ended = false;
    #tasks = new Tasks();

    constructor(module, write) {
        this.exports = new WebAssembly.Instance(module, { kova: {
            write: (stream, at, count) => write(stream, this.bytes(at, count)),
            random: (at, count) => { crypto.getRandomValues(this.bytes(at, count)); },
            monotonic: () => performance.now(),
            wall: () => Date.now(),
            // No page.
            call: () => 3,
            ...this.#tasks.imports,
        } }).exports;
    }

    // Made anew each time, as a call may grow the memory.
    bytes(at, count) { return new Uint8Array(this.exports.memory.buffer, at >>> 0, count >>> 0); }

    call(name, ...args) {
        if (this.#ended) throw new Error("the instance has ended");
        try {
            return this.exports[name](...args);
        } catch (error) {
            this.#ended = true;
            this.#tasks.stop(error);
            throw error;
        }
    }

    // Calls `main`, or what may wait as it does. The program ends with it.
    async run(name, ...args) {
        if (this.#ended) throw new Error("the instance has ended");
        try {
            const result = await this.#tasks.call(this.exports, name, ...args);
            this.#tasks.stop();
            return result;
        } catch (error) {
            this.#ended = true;
            this.#tasks.stop(error);
            throw error;
        }
    }
}

// Writes the arguments of `main`, as C has them, and gives the address of `argv`. They stand from address 16 on, the
// far end of the stack: nothing else is there, and only the runtime may grow the memory.
function put_arguments(instance, args) {
    const texts = args.map((arg) => new TextEncoder().encode(arg + "\0"));
    const argv = 16, room = 1 << 16;
    let at = argv + 4 * (args.length + 1);
    if (texts.reduce((sum, text) => sum + text.length, at) > room) throw new Error("more than 64 KiB of arguments");
    const memory = new DataView(instance.exports.memory.buffer);
    texts.forEach((text, i) => {
        memory.setUint32(argv + 4 * i, at, true);
        instance.bytes(at, text.length).set(text);
        at += text.length;
    });
    memory.setUint32(argv + 4 * args.length, 0, true);
    return argv;
}

async function main([path, ...args]) {
    const { readFileSync, writeFileSync, writeSync } = await import("node:fs");
    const { basename } = await import("node:path");
    if (path === undefined) {
        console.error("usage: node tools/wasm_run.mjs MODULE [ARG...]");
        process.exit(2);
    }

    // As they are, UTF-8 or not, and at once: whoever reads both streams sees one order. A reader that has gone
    // away ends nothing, as a page's console never does.
    const put = (fd, bytes) => {
        while (bytes.length !== 0) {
            try {
                bytes = bytes.subarray(writeSync(fd, bytes));
            } catch (error) {
                if (error.code !== "EAGAIN") return;
                Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 1);
            }
        }
    };
    if (/^[ -~]/.test(readFileSync(path).subarray(0, 1).toString("latin1"))) {
        const { createRequire } = await import("node:module");
        const { resolve } = await import("node:path");
        // As if node had been given the script, whose arguments it reads there.
        process.argv.splice(1, 1);
        process.argv[1] = resolve(path);
        // It throws what C and Kova trap by, and node would end with 1 for that.
        process.on("uncaughtException", (error) => {
            if (!(error instanceof WebAssembly.RuntimeError)) console.error(error);
            process.kill(process.pid, "SIGABRT");
        });
        createRequire(import.meta.url)(process.argv[1]);
        return;
    }
    const { trace } = await import("../lib/runtime/os/browser/trace.mjs");
    let said = "", note;
    const panic_text = new TextDecoder();
    let file, instance, argv;
    try {
        file = readFileSync(path);
        instance = new Instance(new WebAssembly.Module(file), (stream, bytes) => {
            if (stream === 4) { note = new TextDecoder().decode(bytes); return; }
            if (stream === 3) said += panic_text.decode(bytes, { stream: true });
            put(stream === 1 ? 1 : 2, bytes);
        });
        if (typeof instance.exports.main !== "function") throw new Error("a library, which has no `main`");
        argv = put_arguments(instance, [basename(path), ...args]);
    } catch (error) {
        console.error(`${path}: ${error.message}`);
        process.exit(2);
    }
    try {
        process.exitCode = await instance.run("main", args.length + 1, argv) & 0xff;
    } catch (error) {
        // A panic has said why. The rest hasn't, and a stack that overflowed is an address below the memory.
        const more = /memory access/.test(error?.message) ? " (the stack overflowed, or a pointer was bad)" : "";
        if (said === "") console.error(`${error}${more}`);
        if (note !== undefined && said !== "") writeFileSync(note, said.replace(/^panic: /, ""));
        put(2, new TextEncoder().encode(trace(error, file, said)));
        process.kill(process.pid, "SIGABRT");
    }
}

if (globalThis.process?.argv?.[1] !== undefined) {
    const { realpathSync } = await import("node:fs");
    const { pathToFileURL } = await import("node:url");
    if (pathToFileURL(realpathSync(process.argv[1])).href === import.meta.url) await main(process.argv.slice(2));
}
