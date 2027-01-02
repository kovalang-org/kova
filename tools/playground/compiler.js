import {instantiate} from './app.js';
import {readStd} from './std.mjs';
import {pin} from './kit.mjs';

// The generated library fetches app.wasm itself. Count that download too, only during startup.
async function load() {
    const get = self.fetch;
    let loaded = 0, percent = 0;
    let verified;
    self.fetch = async path => {
        const response = await get.call(self, path);
        if (!response.ok) throw Error(`Cannot load ${path}.`);
        const stream = new TransformStream({transform(chunk, controller) {
            loaded += chunk.length;
            const next = Math.min(99, Math.floor(100 * loaded / pin.size));
            if (next > percent) {
                percent = next;
                postMessage({op: 'progress', percent});
            }
            controller.enqueue(chunk);
        }});
        const counted = new Response(response.body.pipeThrough(stream), {headers: response.headers});
        // Hash alongside streaming compilation. Only the generated loader asks for a URL.
        if (path instanceof URL) {
            verified = counted.clone().arrayBuffer().then(bytes => crypto.subtle.digest('SHA-256', bytes))
                .then(hash => Array.from(new Uint8Array(hash), b => b.toString(16).padStart(2, '0')).join('') === pin.wasm)
                .catch(() => false);
        }
        return counted;
    };
    try {
        const read = async name => new Uint8Array(await (await fetch(name)).arrayBuffer());
        const pair = await Promise.all([instantiate(), readStd(read, pin)]);
        if (!await verified) throw Error('Compiler checksum mismatch');
        return pair;
    } finally {
        self.fetch = get;
    }
}

// The shared compiler code converts byte positions to zero-based UTF-16 line/column pairs.
// Only this boundary knows that the page addresses the whole string instead.
function positions(text) {
    const starts = [0];
    for (let i = text.indexOf('\n'); i >= 0; i = text.indexOf('\n', i + 1)) starts.push(i + 1);
    return {
        point(offset) {
            let line = starts.length - 1;
            while (line && starts[line] > offset) line--;
            return [line, offset - starts[line]];
        },
        range([a, b, c, d]) { return {from: starts[a] + b, to: starts[c] + d}; },
    };
}

function answer(lib, session, editor, reply, text, offset) {
    const {op} = reply;
    const help = op === 'cursor' || op === 'hover';
    if (help && (!Number.isInteger(offset) || offset < 0 || offset > text.length)) {
        reply.status = 'error';
        return;
    }
    const pos = help ? positions(text) : null;
    const result = help ? lib.editor_help(session, editor, text, ...pos.point(offset), op === 'hover')
        : op === 'format' ? lib.format(text)
        : op === 'run' ? lib.compile(session, text) : lib.check(session, text);
    try {
        const rows = lib.has_diagnostics(result) ? lib.diagnostics(result, text) : [];
        reply.status = lib.status(result);
        reply.discard = lib.discard(result);
        reply.truncated = lib.truncated(result);
        const {range} = pos ?? (rows.length ? positions(text) : {});
        const edit = ({range: span, text}) => ({...range(span), text});
        for (let i = 0; i < rows.length; i += 6) {
            const severity = rows[i], line = Number(rows[i + 1]), column = Number(rows[i + 2]);
            const diagnostic = {severity, message: rows[i + 3]};
            if (line && column) {
                const col = Number(rows[i + 4]);
                Object.assign(diagnostic, {line, column}, range([line - 1, col, line - 1, col]));
                if (rows[i + 5]) diagnostic.edits = JSON.parse(rows[i + 5]).map(edit);
            }
            reply.diagnostics.push(diagnostic);
        }
        if (reply.status === 'text-limit' || reply.status === 'program-limit') return;
        if (help) {
            const data = JSON.parse(lib.formatted(result) || 'null');
            if (op === 'hover') {
                reply.hover = data && {...range(data.range), ...data.content};
            } else {
                const list = data?.answer.completion;
                if (data?.answer.signature) reply.signature = {...data.answer.signature, doc: data.doc};
                reply.completion = list ? {...range(list.range), recheck: list.recheck,
                    items: list.items.map(item => ({label: item.label, kind: item.kind, detail: item.detail,
                        doc: item.doc, insert: item.label, args: item.arguments ?? null,
                        edits: item.import ? [edit(item.import)] : []}))} : null;
            }
        } else if (reply.status === 'ok') {
            if (op === 'format') reply.text = lib.formatted(result);
            if (op === 'run') reply.bytes = lib.program(result);
        } else if (op === 'run') {
            const message = lib.formatted(result);
            if (message) reply.diagnostics.push({severity: 'error', message});
        }
    } finally {
        result.free();
    }
}

async function boot() {
    const [lib, {manifest, prefix, runtime, std, tables, docs}] = await load();
    const stamp = Uint8Array.from(manifest.stamp.match(/../g), pair => parseInt(pair, 16));
    const session = lib.open(prefix, stamp, manifest.paths, manifest.modules, runtime, std);
    if (!session) throw Error('Cannot open the compiler bundle. Reload the page.');
    manifest.headers.forEach(({path, file, line, col, text}, i) =>
        lib.header(session, path, file, line, col, text, tables[i]));
    const editor = lib.open_editor();
    let sources;
    onmessage = ({data: {op, generation, revision, text, offset}}) => {
        const reply = {op, generation, revision, diagnostics: []};
        if (op === 'hover') reply.hover = null;
        if (op === 'cursor') reply.completion = reply.signature = null;
        try {
            if (new TextEncoder().encode(text).length > 65536) reply.status = 'text-limit';
            else {
                if (sources && (op === 'cursor' || op === 'hover')) {
                    for (const [path, source] of sources) lib.source(editor, path, source);
                    sources = null;
                }
                answer(lib, session, editor, reply, text, offset);
            }
        } catch (error) {
            const detail = error.message;
            reply.status = /call stack|too much recursion|stack overflow|compiler stack low/i.test(detail) ? 'depth'
                : /out of memory/i.test(detail) ? 'memory' : 'internal';
            reply.discard = true;
        }
        postMessage(reply, reply.bytes ? [reply.bytes.buffer] : []);
        if (reply.discard || reply.status === 'internal') close();
    };
    postMessage({op: 'progress', percent: 100});
    postMessage({op: 'ready', features: ['cursor', 'hover', 'fixes']});
    // A missing or stale download must not disable checking or the checker's own signatures.
    sources = await docs().catch(() => null);
}
boot().catch(() => {
    postMessage({op: 'failed', message: 'Couldn’t load the compiler. Reload the page or try again.'});
    close();
});
