import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFile } from 'node:fs/promises';
import { readStd } from '../../../tools/playground/std.mjs';

const read = name => readFile(`${process.argv[2]}/${name}`);
const build = (await readFile(process.argv[3])).subarray(0, 32).toString('hex');
const digest = bytes => createHash('sha256').update(bytes).digest('hex');
const pin = { build, sha256: digest(await read('std.json')) };
const { manifest, tables } = await readStd(read, pin);
assert(manifest.modules.includes('std::http'));
// An import added deep in std can change the download. Review the added modules and size.
const directories = new Set(manifest.paths.map(p => p.slice(0, p.lastIndexOf('/') + 1)));
assert.deepEqual([...directories], [
    '', 'ascii/', 'base64/', 'fs/', 'hex/', 'json/', 'math/', 'mem/', 'os/', 'path/',
    'ptr/', 'radix/', 'random/', 'serde/', 'stderr/', 'stdout/', 'time/', 'utf8/', 'vectors/',
]);
assert(manifest.paths.includes('math/c.h'));
assert.deepEqual(manifest.paths, manifest.paths.toSorted());
assert.equal(tables.length, manifest.headers.length);
assert.equal(manifest.headers.find(h => h.path === 'math/c.h').text, 'import c');
const mismatch = /Mismatched playground file/;
await assert.rejects(readStd(read, { ...pin, build: 'other' }), mismatch);
for (const name of ['std.json', ...manifest.files.map(f => f.name), ...manifest.headers.map(h => h.table.name)]) {
    await assert.rejects(readStd(path => read(path === name ? 'missing' : path), pin), mismatch);
    await assert.rejects(readStd(async path => {
        const bytes = await read(path);
        if (path === name) bytes[bytes.length - 1] ^= 1;
        return bytes;
    }, pin), mismatch);
}
await assert.rejects(readStd(path => read(path === 'std.o' ? 'runtime-dev.o' : path), pin), mismatch);
// A bad producer: even with a matching digest, never accept the image's own stamp or omit a table.
for (const change of [
    { stamp: '0'.repeat(64) }, { target: 'linux-x86_64' }, { headers: [] },
    { files: [{ name: 'std.bin,runtime-dev.o,std.o' }] },
    { paths: manifest.paths.map(p => p.endsWith('.kova') ? p.replace('math/', 'math/sub/') : p) },
]) {
    const bytes = Buffer.from(JSON.stringify({ ...manifest, ...change }));
    await assert.rejects(readStd(async name => name === 'std.json' ? bytes : read(name),
                                { build, sha256: digest(bytes) }), mismatch);
}
