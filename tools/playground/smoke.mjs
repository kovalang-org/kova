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
    if (op === 'ready') expect(['cursor', 'hover', 'fixes'].every(f => reply.features.includes(f)), reply);
}
async function ask(op, text, status = 'ok', offset) {
    worker.postMessage({op, generation, revision: ++revision, text, offset});
    const reply = await receive();
    expect(reply.op === op && reply.generation === generation && reply.revision === revision &&
        reply.status === status, {...reply, bytes: reply.bytes?.length});
    return reply;
}

function offset(text, {line, character}) {
    return text.split('\n').slice(0, line).reduce((at, s) => at + s.length + 1, character);
}

function snippet({insert, args}) {
    if (args === null) return insert;
    return insert + '(' + args.map((arg, i) => arg.replace(/\w+$/, name => `\${${i+1}:${name}}`)).join(', ') + ')';
}

async function compareHelp({method, text, status, expected, offset: at}) {
    const result = await ask(method === 'hover' ? 'hover' : 'cursor', text, status, at);
    const matches = (actual, range) => actual.from === offset(text, range.start) && actual.to === offset(text, range.end);
    if (method === 'hover') {
        const h = result.hover;
        expect(h && matches(h, expected.range) && expected.contents.value ===
            '```kova\n' + h.code + '\n```' + (h.doc ? '\n\n' + h.doc : ''), {result, expected});
    } else if (method === 'signatureHelp') {
        const sig = result.signature, [wanted] = expected.signatures;
        expect(sig?.label === wanted.label && sig.active === expected.activeParameter && sig.doc === 'Add two numbers.' &&
            JSON.stringify(sig.parameters) === JSON.stringify(wanted.parameters.map(p => p.label)), {result, expected});
    } else {
        const list = result.completion;
        expect(list?.recheck === expected.isIncomplete && list.items.length === expected.items.length, result);
        for (const [i, item] of list.items.entries()) {
            const wanted = expected.items[i], edits = wanted.additionalTextEdits || [];
            expect(item.label === wanted.label && ({method: 2, function: 3})[item.kind] === wanted.kind &&
                item.detail === wanted.detail && item.doc === wanted.documentation && matches(list, wanted.textEdit.range) &&
                snippet(item) === wanted.textEdit.newText && item.edits.length === edits.length &&
                edits.every((e, j) => matches(item.edits[j], e.range) && item.edits[j].text === e.newText), {item, wanted});
        }
    }
}

const help = await (await fetch('help.json')).json();
await open('broken/compiler.js', 'failed');
async function withoutDocs(path) {
    await open(path, 'ready');
    await ask('run', cases.math.text);
    const bare = await ask('cursor', help[0].text, 'error', help[0].offset);
    expect(bare.completion?.items.some(item => item.label === 'push' && item.doc === ''), bare);
}
await withoutDocs('sync.js');
for (const [name, severity] of [['bad', 'error'], ['warning', 'warning'], ['large', 'error']]) {
    const {formatted, messages} = cases[name];
    const reply = await ask('check', formatted, severity === 'error' ? 'error' : 'ok');
    const [d] = reply.diagnostics;
    if (name === 'warning') expect(d?.message.includes('\nnote: '), reply);
    if (name === 'bad') expect(d?.message.includes('\nfix: '), reply);
    expect(d?.severity === severity && messages.includes(`main.kova:${d.line}:${d.column}: ${severity}`) &&
        d.message.split('\n').every(line => messages.includes(line)), {messages, reply});
}
// Give the optional docs time to arrive, without relying on a particular fetch order.
const std = help.at(-1);
for (let i = 0; i < 50; i++) {
    if ((await ask('hover', std.text, 'ok', std.offset)).hover?.doc) break;
    await new Promise(resolve => setTimeout(resolve, 20));
}
for (const sample of help) await compareHelp(sample);
const edge = '// 🍋 values.\r\nfn main() { if "values." != "" {} }';
for (const op of ['hover', 'cursor']) {
    for (const [text, at, status] of [
        ['', 0, 'ok'], [edge, 0, 'ok'], [edge, edge.length, 'ok'],
        [edge, edge.indexOf('values.') + 7, 'ok'], [edge, edge.lastIndexOf('values.') + 7, 'ok'],
        [edge, -1, 'error'], [edge, edge.length + 1, 'error'], [edge, 4, 'error'], ['fn main(', 8, 'error'],
    ]) {
        const result = await ask(op, text, status, at);
        expect(!result.discard && (op === 'hover' ? result.hover === null :
            result.completion === null && result.signature === null), result);
    }
}
async function repeat() {
    let result;
    for (let i = 0; i < 24; i++) {
        result = await ask('cursor', help[0].text, 'error', help[0].offset);
        expect(result.completion?.items.length, result);
    }
    return result.memory;
}
const warm = await repeat();
expect(warm && await repeat() === warm, 'cursor memory grew after warmup');
await ask('run', cases.math.text);
const wrong = help.find(c => c.text.includes('.push(1)')).text;
const [problem] = (await ask('check', wrong, 'error')).diagnostics;
const dot = wrong.indexOf('.push');
expect(problem.from === dot + 1 && problem.to === dot + 1 &&
    JSON.stringify(problem.edits) === JSON.stringify([{from: dot, to: dot + 1, text: '->'}]), problem);
await ask('check', wrong.replace('.push', '->push'));
const tentative = await ask('check', 'fn main() { let myValue: u8 = 1\n if myValue > 0 {} }', 'error');
expect(tentative.diagnostics.length && tentative.diagnostics.every(d => !d.edits), tentative);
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
const deep = `fn main() { if u32(1)${' + 1'.repeat(4096)} == 0 {} }`;
for (const [op, path] of [['check', 'stale.js'], ['cursor', 'missing.js'], ['hover', null]]) {
    const trap = await ask(op, deep, 'depth', 3);
    expect(trap.discard, trap);
    if (path) await withoutDocs(path);
}
await open('compiler.js', 'ready');
await ask('run', cases.math.text);
worker.terminate();
await give('ok');
