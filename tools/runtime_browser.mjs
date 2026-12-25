// The JavaScript side of `tools/runtime_conformance.py browser-wasm`, in node and in a browser's page alike: what
// the runtime imports (`lib/runtime/os/browser/system.h`), and the running of its test programs.

// An instance as the runtime expects one: its four functions, the text it wrote, and no call into it once one has
// thrown.
class Instance {
    // By stream: standard output, standard error, and a panic's.
    text = ["", "", "", ""];
    #decoders = this.text.map(() => new TextDecoder());
    #ended = false;

    constructor(module) {
        this.exports = new WebAssembly.Instance(module, { kova: {
            write: (stream, at, count) => {
                this.text[stream] += this.#decoders[stream].decode(this.bytes(at, count), { stream: true });
            },
            random: (at, count) => { crypto.getRandomValues(this.bytes(at, count)); },
            monotonic: () => performance.now(),
            wall: () => Date.now(),
        } }).exports;
    }

    // Made anew each time, as a call may grow the memory.
    bytes(at, count) { return new Uint8Array(this.exports.memory.buffer, at >>> 0, count >>> 0); }

    string(at) {
        const memory = new Uint8Array(this.exports.memory.buffer);
        return new TextDecoder().decode(memory.subarray(at >>> 0, memory.indexOf(0, at >>> 0)));
    }

    call(name, ...args) {
        if (this.#ended) throw new Error("the instance has ended");
        try {
            return this.exports[name](...args);
        } catch (error) {
            this.#ended = true;
            throw error;
        }
    }
}

const PRINTED = ["", "one\ntwo, é and", "apart\ufffd\n", ""];

// Runs the program of `bytes`: a suite, or one with a `main`. Gives what it says, and whether all passed.
export function run(name, bytes) {
    const module = new WebAssembly.Module(bytes);
    const said = [];
    let failed = 0, checks = 0;
    const fail = (what) => { failed++; said.push(`${name}: ${what}`); };
    for (const { module: from, name: what } of WebAssembly.Module.imports(module))
        if (from !== "kova" || !["write", "random", "monotonic", "wall"].includes(what)) fail(`imports ${from}.${what}`);

    if (!WebAssembly.Module.exports(module).some((e) => e.name === "test_run")) {
        const it = new Instance(module);
        try {
            if (it.call("main") !== 0) fail("main gave a failure");
        } catch (error) {
            fail(error.message);
        }
        for (const text of it.text) if (text !== "") said.push(text.trimEnd());
        return { said, passed: failed === 0 };
    }

    const list = new Instance(module);
    for (let i = 0; i < list.call("test_count"); i++) {
        const test = list.string(list.call("test_name", i)), it = new Instance(module);
        try {
            const bad = it.call("test_run", i);
            if (bad !== 0) fail(`${test}: ${bad} checks failed`);
            checks += it.call("test_checks");
        } catch (error) {
            fail(`${test}: ${error.message}`);
        }
        if (test === "print" ? it.text.some((text, k) => text !== PRINTED[k]) : test !== "checked" && it.text.some((text) => text !== ""))
            fail(`${test} wrote ${JSON.stringify(it.text)}`);
    }
    for (let i = 0; i < list.call("end_count"); i++) {
        const end = list.string(list.call("end_name", i)), says = list.string(list.call("end_says", i));
        const it = new Instance(module);
        let thrown = null;
        try {
            it.call("end_run", i);
        } catch (error) {
            thrown = error;
        }
        checks += 3;
        if (!(thrown instanceof WebAssembly.RuntimeError || thrown instanceof RangeError)) fail(`${end}: threw ${thrown}`);
        if (it.text[3].split("\n")[0] !== says || it.text[1] !== "" || it.text[2] !== "")
            fail(`${end}: wrote ${JSON.stringify(it.text)}, not ${JSON.stringify(says)}`);
        try {
            it.call("test_checks");
            fail(`${end}: a later call ran`);
        } catch {
            // Refused, as it should be.
        }
    }
    if (failed === 0) said.push(`browser conformance: ${checks} checks passed`);
    return { said, passed: failed === 0 };
}

if (globalThis.process?.argv) {
    const { readFileSync } = await import("node:fs");
    const file = process.argv[2], { said, passed } = run(file.split("/").at(-1), readFileSync(file));
    for (const line of said) console.log(line);
    process.exitCode = passed ? 0 : 1;
}
