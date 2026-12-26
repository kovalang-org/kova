import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { Instance } from '../../../tools/wasm_run.mjs';
import { trace } from '../../../lib/runtime/os/browser/trace.mjs';

const bytes = readFileSync(process.argv[2]);
let panic = '';
const instance = new Instance(new WebAssembly.Module(bytes), (stream, text) => {
    if (stream === 3) panic += new TextDecoder().decode(text);
});
assert.throws(() => instance.call('main', 0, 0), error => {
    assert.match(panic, /^panic: out of memory/);
    if (process.argv[3] === 'dev') assert.match(trace(error, bytes, panic), /in main\s+.*main\.kova:2/);
    return error instanceof WebAssembly.RuntimeError;
});
