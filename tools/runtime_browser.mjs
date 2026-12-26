// The JavaScript side of `tools/runtime_conformance.py browser-wasm`, in node and in a browser's page alike:
// the running of the runtime's test programs, each an instance as `wasm_run.mjs` makes them.

import { Instance } from "./wasm_run.mjs";

// The stream of a suite with a `main` for the name of each test it begins.
const BEGUN = 5;

// With the text it wrote.
class Written extends Instance {
    // By stream, from 1 on: standard output, standard error, and a panic's.
    text = ["", "", "", ""];
    #decoders = this.text.map(() => new TextDecoder());

    constructor(module, begin) {
        super(module, (stream, bytes) => {
            if (stream === BEGUN) begin(new TextDecoder().decode(bytes));
            else this.text[stream] += this.#decoders[stream].decode(bytes, { stream: true });
        });
    }

    string(at) {
        const memory = new Uint8Array(this.exports.memory.buffer);
        return new TextDecoder().decode(memory.subarray(at >>> 0, memory.indexOf(0, at >>> 0)));
    }
}

const PRINTED = ["", "one\ntwo, é and", "apart\ufffd\n", ""];

// Runs the program of `bytes`: a suite, or one with a `main`. Gives what it says, and whether all passed.
// `begin` gets the name of each test before it runs.
export async function run(name, bytes, begin = () => {}) {
    begin(name);
    const module = new WebAssembly.Module(bytes);
    const said = [];
    let failed = 0, checks = 0;
    const fail = (what) => { failed++; said.push(`${name}: ${what}`); };
    for (const { module: from, name: what } of WebAssembly.Module.imports(module))
        if (from !== "kova" || !["write", "random", "monotonic", "wall", "suspend", "turn", "timer"].includes(what)) fail(`imports ${from}.${what}`);

    if (!WebAssembly.Module.exports(module).some((e) => e.name === "test_run")) {
        const it = new Written(module, (test) => begin(`${name}: ${test}`));
        const ticks = it.exports.test_tick && setInterval(() => it.call("test_tick"), 5);
        try {
            // Clang's name for a `main` that takes arguments; there are none.
            if (await it.run(it.exports.__main_argc_argv ? "__main_argc_argv" : "main", 0, 0) !== 0) fail("main gave a failure");
        } catch (error) {
            fail(error.message);
        }
        clearInterval(ticks);
        for (const text of it.text) if (text !== "") said.push(text.trimEnd());
        return { said, passed: failed === 0 };
    }

    const list = new Written(module);
    for (let i = 0; i < list.call("test_count"); i++) {
        const test = list.string(list.call("test_name", i)), it = new Written(module);
        begin(`${name}: ${test}`);
        try {
            const bad = await it.run("test_run", i);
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
        const it = new Written(module);
        begin(`${name}: ${end}`);
        let thrown = null;
        try {
            await it.run("end_run", i);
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
    const file = process.argv[2], { said, passed } = await run(file.split("/").at(-1), readFileSync(file));
    for (const line of said) console.log(line);
    process.exitCode = passed ? 0 : 1;
}
