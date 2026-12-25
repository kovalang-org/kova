// node run.mjs MODULE ROWS: calls the module's functions on the rows of a file, and writes back what they left. A row
// has 64 bytes and starts with its function's number; the function takes the row's address.
import { readFileSync, writeFileSync } from "node:fs";

const [module, path] = process.argv.slice(2);
const rows = readFileSync(path);
const exports = new WebAssembly.Instance(new WebAssembly.Module(readFileSync(module))).exports;
exports.memory.grow(Math.ceil(rows.length / 65536));
const memory = Buffer.from(exports.memory.buffer);
rows.copy(memory);
for (let at = 0; at < rows.length; at += 64) exports[`f${memory.readUInt32LE(at)}`](at);
writeFileSync(path, memory.subarray(0, rows.length));
