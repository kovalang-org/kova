// The kit pins the digest of std.json alongside the compiler it built with `build`. Never
// obtain either expected value from the download. `read` supplies fresh Uint8Arrays by name.
function mismatch(name) {
    throw new Error(`Mismatched playground file ${name}; reload the matching compiler and standard library.`);
}

function hex(bytes) {
    return Array.from(bytes, byte => byte.toString(16).padStart(2, '0')).join('');
}

export async function readStd(read, { build, sha256 }) {
    async function checked(name, expected) {
        const bytes = await read(name).catch(() => mismatch(name));
        if (!(bytes instanceof Uint8Array) || hex(new Uint8Array(await crypto.subtle.digest('SHA-256', bytes))) !== expected) {
            mismatch(name);
        }
        return bytes;
    }

    const manifest = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(await checked('std.json', sha256)));
    const { target, paths, headers, files, stamp } = manifest;
    const names = ['std.bin', 'runtime-dev.o', 'std.o'];
    if (manifest.build !== build || target !== 'browser-wasm' || !/^[a-f0-9]{64}$/.test(stamp) ||
        files.length !== names.length || names.some((name, i) => files[i]?.name !== name)) mismatch('std.json');

    // File numbers count Kova files only. Every C module needs exactly one table, in order
    // of first import (not necessarily the order of the header paths in the prefix frame).
    const sources = paths.filter(p => p.endsWith('.kova'));
    const required = new Set(paths.filter(p => p.endsWith('/c.h')));
    let previous = -1;
    for (const [i, h] of headers.entries()) {
        const source = sources[h.file];
        if (!required.delete(h.path) || !Number.isInteger(h.file) || h.file <= previous || !source ||
            source.slice(0, source.lastIndexOf('/') + 1) + 'c.h' !== h.path ||
            h.table?.name !== `header-${i}.bin`) mismatch('std.json');
        previous = h.file;
    }
    if (required.size) mismatch('std.json');
    const [prefix, runtime, std, ...tables] = await Promise.all([...files, ...headers.map(h => h.table)]
        .map(f => checked(f.name, f.sha256)));
    if (hex(prefix.subarray(0, 32)) !== stamp) mismatch('std.bin');
    async function docs() {
        const bytes = await checked('std.docs.json', manifest.docs.sha256);
        const texts = JSON.parse(new TextDecoder('utf-8', { fatal: true }).decode(bytes));
        return sources.map((path, i) => ['std/' + path, texts[i]]);
    }
    return { manifest, prefix, runtime, std, tables, docs };
}
