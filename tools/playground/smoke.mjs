import {Instance} from './tools/wasm_run.mjs';
import {trace} from './trace.mjs';

function expect(ok, detail) {
    if (!ok) throw Error(JSON.stringify(detail));
}

const bytes = async name => new Uint8Array(await (await fetch(name)).arrayBuffer());
const cases = await (await fetch('cases.json')).json();
const compiler = await WebAssembly.compile(await bytes('app.wasm'));
for (const item of WebAssembly.Module.imports(compiler)) {
    expect(item.module === 'kova' && item.kind === 'function' &&
        ['write', 'turn', 'random', 'monotonic'].includes(item.name), item);
}
function bounded(memory) {
    try { memory.grow(2049 - memory.buffer.byteLength / 65536); }
    catch (error) { if (error instanceof RangeError) return; throw error; }
    throw Error('memory can exceed 128 MiB');
}
const imports = Object.fromEntries(WebAssembly.Module.imports(compiler).map(({name}) => [name, () => {}]));
bounded((await WebAssembly.instantiate(compiler, {kova: imports})).exports.memory);

async function run(program) {
    const streams = ['', '', '', ''];
    const instance = new Instance(await WebAssembly.compile(program), (stream, bytes) => {
        streams[stream] += new TextDecoder().decode(bytes);
    });
    bounded(instance.exports.memory);
    try {
        return {streams, status: await instance.run('main', 0, 0)};
    } catch (error) {
        return {streams, trace: trace(error, program, streams[3])};
    }
}

let worker, generation = 0, revision = 0;
function receive() {
    return new Promise((resolve, reject) => {
        worker.onmessage = ({data}) => { if (data.op !== 'progress') resolve(data); };
        worker.onerror = event => reject(Error(event.message));
    });
}
async function open(path, op) {
    worker?.terminate();
    generation++;
    worker = new Worker(path, {type: 'module'});
    const reply = await receive();
    expect(reply.op === op, reply);
}
async function ask(op, text, status = 'ok') {
    worker.postMessage({op, generation, revision: ++revision, text});
    const reply = await receive();
    expect(reply.op === op && reply.generation === generation && reply.revision === revision &&
        reply.status === status, {...reply, bytes: reply.bytes?.length});
    return reply;
}

await open('broken/compiler.js', 'failed');
await open('sync.js', 'ready');
for (const [name, severity] of [['bad', 'error'], ['warning', 'warning'], ['large', 'error']]) {
    const {formatted, messages} = cases[name];
    const reply = await ask('check', formatted, severity === 'error' ? 'error' : 'ok');
    const [d] = reply.diagnostics;
    if (name === 'warning') expect(d?.message.includes('\nnote: '), reply);
    if (name === 'bad') expect(d?.message.includes('\nfix: '), reply);
    expect(d?.severity === severity && messages.includes(`main.kova:${d.line}:${d.column}: ${severity}`) &&
        d.message.split('\n').every(line => messages.includes(line)), {messages, reply});
}
await ask('run', cases.bad.text, 'error');
await ask('format', 'fn main(', 'error');
await ask('check', 'é'.repeat(32769), 'text-limit');
const flood = await ask('check', `fn main() {\n${'missing()\n'.repeat(6000)}}`, 'error');
expect(flood.truncated && flood.diagnostics.length > 0, 'diagnostic limit');
const expanded = `fn main() {${'if true {'.repeat(10)}${'f()\n'.repeat(15000)}${'}'.repeat(11)}`;
const limited = await ask('format', expanded, 'text-limit');
expect(!('text' in limited), 'partial formatting');
for (const name of ['std::http', 'c', 'js']) {
    await ask('check', `import ${name}\nfn main() {}`, 'unsupported');
}
await ask('check', 'fn main() { testing::expect(true) }', 'unsupported');
await ask('check', 'import std::math as testing\nfn main() { if testing::sin(0.0) > 1.0 {} }', 'error');
await ask('check', 'import std::unknown\nfn main() {}', 'error');
for (const name of ['math', 'panic']) {
    const {text, formatted} = cases[name];
    const result = await ask('format', text);
    expect(result.text === formatted, {result, formatted});
    const actual = await run((await ask('run', formatted)).bytes);
    const wanted = await run(await bytes(`${name}.wasm`));
    expect(JSON.stringify(actual) === JSON.stringify(wanted) &&
        (name === 'math' ? actual.streams[1].startsWith('0.84') : actual.trace?.includes('main.kova')), {actual, wanted});
}
await ask('check', 'fn main() { if u8x16.filled(0).sum() != 0 { panic("sum") } }');
const long = 'x'.repeat(24000);
const calls = Array.from({length: 200}, (_, i) => `g([${i+1}]u8.filled(0), [${i+1}]u8.filled(0))`).join('\n');
const large = await ask('run', `fn ${long}<T>(x: T, y: T) {}\nfn g<T>(x: T, y: T) { ${long}(x, x) }\nfn main() {\n${calls}\n}`, 'program-limit');
expect(!large.bytes && !large.discard, 'program limit');
const trap = await ask('check', `fn main() { if u32(1)${' + 1'.repeat(4096)} == 0 {} }`, 'depth');
expect(trap.discard, trap);
await open('compiler.js', 'ready');
await ask('run', cases.math.text);
worker.terminate();
await give('ok');
