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

function answer(lib, session, reply, text) {
    const {op} = reply;
    const result = op === 'format' ? lib.format(text)
        : op === 'run' ? lib.compile(session, text) : lib.check(session, text);
    try {
        reply.status = lib.status(result);
        reply.discard = lib.discard(result);
        reply.truncated = lib.truncated(result);
        const rows = lib.diagnostics(result);
        for (let i = 0; i < rows.length; i += 4) {
            const severity = rows[i], line = Number(rows[i + 1]), column = Number(rows[i + 2]);
            const diagnostic = {severity, message: rows[i + 3]};
            if (line && column) Object.assign(diagnostic, {line, column});
            reply.diagnostics.push(diagnostic);
        }
        if (reply.status === 'ok') {
            if (op === 'format') reply.text = lib.formatted(result);
            if (op === 'run') reply.bytes = lib.program(result);
        }
    } finally {
        result.free();
    }
}

async function boot() {
    const [lib, {manifest, prefix, runtime, std, tables}] = await load();
    const stamp = Uint8Array.from(manifest.stamp.match(/../g), pair => parseInt(pair, 16));
    const session = lib.open(prefix, stamp, manifest.paths, manifest.modules, runtime, std);
    if (!session) throw Error('Cannot open the compiler bundle. Reload the page.');
    manifest.headers.forEach(({path, file, line, col, text}, i) =>
        lib.header(session, path, file, line, col, text, tables[i]));
    onmessage = ({data: {op, generation, revision, text}}) => {
        const reply = {op, generation, revision, diagnostics: []};
        try {
            if (new TextEncoder().encode(text).length > 65536) reply.status = 'text-limit';
            else answer(lib, session, reply, text);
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
    postMessage({op: 'ready'});
}
boot().catch(() => {
    postMessage({op: 'failed', message: 'Couldn’t load the compiler. Reload the page or try again.'});
    close();
});
