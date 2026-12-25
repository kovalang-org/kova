// node check.mjs FILE...: runs each module linked of runtime.o and the tests' own object, and says what it did.
// Right is: -62 "Kova\nfrom C\n"
import { readFileSync } from 'node:fs';
for (const file of process.argv.slice(2)) {
    let memory;
    let text = '';
    const write = (at, len) => { text += new TextDecoder().decode(new Uint8Array(memory.buffer, at, len)); };
    const { instance } = await WebAssembly.instantiate(readFileSync(file), { js: { write } });
    memory = instance.exports.memory;
    console.log(file, instance.exports.run(5), JSON.stringify(text));
}
