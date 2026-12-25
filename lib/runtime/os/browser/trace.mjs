// The calls that a panic, or anything else that a call into the program threw, came through: a development build's
// trace, in the words of a native program's (`core/trace.h`).
//
// The browser's `error.stack` says where in the module each frame is, and the module's source map which place in the
// source that is (`src/link/wasm/source_map.kova`). Chrome and Firefox give the byte that a frame's call starts at.
// Safari gives only the function, so there a frame is at the calls it makes to the next one: mostly one, else
// all of them are shown. A line that isn't known is said to be so.

// Browsers keep ten frames or a hundred unless told, from here on for the whole page. Where `Error` is frozen this
// does nothing.
Reflect.set(Error, "stackTraceLimit", 100_000);

const LINES = 20;

// The trace's lines, each with its newline, of `error`, which left the module whose file is `bytes`, an `Uint8Array`.
// `said` is the panic's message. Empty if the module has no places, as a release build, or if anything is amiss: a
// trace is more than the message, which is shown before this is called.
export function trace(error, bytes, said = "") {
    try {
        const module = read_module(bytes);
        return print(frames(error.stack, module, place_said(said.trimEnd(), module.sources)));
    } catch {
        return "";
    }
}

// How many functions it imports, which have the first numbers; its own: where each starts and ends, its type, and its
// name if it is the program's; the number of the one that starts a task; the map's files; and by the byte of each call its places: `{name, at}`, one more
// outside each function that was inlined, or `{}` for a call without one.
function read_module(bytes) {
    const module = { bytes, imported: 0, functions: [], sources: [], places: new Map() };
    const types = [];
    for (let at = 8; at < bytes.length;) {
        const id = bytes[at];
        const [size, start] = number(bytes, at + 1);
        const end = start + size;
        if (id === 2) module.imported = number(bytes, start)[0];
        if (id === 3) {
            for (let [, from] = number(bytes, start), type; from < end;) {
                [type, from] = number(bytes, from);
                types.push(type);
            }
        }
        if (id === 10) {
            for (let [, from] = number(bytes, start); from < end;) {
                const [length, body] = number(bytes, from);
                from = body + length;
                module.functions.push({ start: body, end: from, type: types[module.functions.length] });
            }
        }
        if (id === 0) {
            const [name, rest] = text(bytes, start);
            if (name === "sourceMappingURL") read_map(text(bytes, rest)[0], module);
            if (name === "name") module.starts_task = named(bytes, rest, "kova_native_task_run");
        }
        at = end;
    }
    // What the map has at a function's first byte is the function's own. A stack that overflows does so there, at no
    // call.
    for (const f of module.functions) {
        f.name = module.places.get(f.start)?.[0].name;
        module.places.delete(f.start);
    }
    return module;
}

// An unsigned LEB128, and where the next byte is.
function number(bytes, at) {
    let n = 0;
    for (let scale = 1; ; scale *= 128) {
        const byte = bytes[at++];
        n += (byte & 127) * scale;
        if (!(byte & 128)) return [n, at];
    }
}

function text(bytes, at) {
    const [length, start] = number(bytes, at);
    return [new TextDecoder().decode(bytes.subarray(start, start + length)), start + length];
}

// The number of the function `wanted`, by the names of functions, which are the section's first part.
function named(bytes, start, wanted) {
    let [count, at] = number(bytes, number(bytes, start + 1)[1]);
    for (let index, name; count > 0; count--) {
        [index, at] = number(bytes, at);
        [name, at] = text(bytes, at);
        if (name === wanted) return index;
    }
}

function read_map(url, module) {
    const { sources, names, mappings } = JSON.parse(decodeURIComponent(url.slice(url.indexOf(",") + 1)));
    const digits = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    const last = [0, 0, 0, 0, 0];
    for (const segment of mappings.split(",")) {
        let field = 0, value = 0, shift = 0;
        for (const digit of segment) {
            const bits = digits.indexOf(digit);
            value |= (bits & 31) << shift;
            shift += 5;
            if (bits & 32) continue;
            last[field++] += value & 1 ? -(value >>> 1) : value >>> 1;
            value = shift = 0;
        }
        const [at, source, line, column, name] = last;
        if (!module.places.has(at)) module.places.set(at, []);
        module.places.get(at).push(field === 1 ? {}
            : { name: names[name], at: `${sources[source]}:${line + 1}:${column + 1}` });
    }
    module.sources = sources;
}

// The place that a panic's message ends with, whose file may have ` at ` in its name.
function place_said(said, sources) {
    const [place] = /:\d+:\d+$/.exec(said) ?? [""];
    const rest = said.slice(0, said.length - place.length);
    const files = sources.filter((source) => place && rest.endsWith(` at ${source}`));
    return files.length ? files.reduce((a, b) => a.length > b.length ? a : b) + place : undefined;
}

// The frames of Kova's functions, the innermost first. `here` is the panic's place: that of the innermost frame, or if
// that is in `std`, of the innermost outside it.
function frames(stack, module, here) {
    const found = [];
    // What the frame before calls: a function of the module, or "js"; the innermost calls nothing.
    let callee;
    for (const line of stack.trimEnd().split("\n")) {
        const [, index, offset] = /wasm-function\[(\d+)\](?::(0x[0-9a-f]+))?\)?$/.exec(line) ?? [];
        const f = module.functions[index - module.imported];
        // Not a function of the module that `bytes` are, but of another's.
        if (offset && f && !(offset >= f.start && offset < f.end)) continue;
        // A task may run on the stack of the block's end that waits for it: its trace is its own.
        if (index !== undefined && Number(index) === module.starts_task) {
            callee = "js";
            break;
        }
        let calls = [];
        if (f) {
            calls = offset ? [module.places.get(Number(offset))].filter(Boolean) : calls_of(module, f, callee);
            // A trap that is no call, or a call that the map doesn't have.
            if (calls.length === 0 && f.name) calls = [[{}]];
        }
        callee = f ? Number(index) : "js";
        if (!found.some(({ name }) => name)) {
            const known = calls.filter(([place]) => place.at === here);
            if (here && known.length !== 0) calls = known;
        }
        // Calls that differ in more than the last place are of functions that were inlined, whose line is known.
        calls[0]?.forEach(({ name }, i) => {
            found.push({ name: name ?? f.name, at: new Set(calls.map((places) => places[i]?.at)) });
        });
    }
    if (here && found[0]?.name) found[0].at = new Set([here]);
    // What `kova build` puts around a library's function, for JavaScript to call; a function that waits has a task,
    // whose start in `std` lies below.
    const wrapper = found.findIndex(({ name }) => /^kova(Call|Task|Drop)_/.test(name));
    if (wrapper >= 0) {
        found.length = wrapper;
        callee = "js";
    }
    // JavaScript makes the first call into a module, unless the browser cut the stack, as Firefox does a deep one.
    found.cut = callee !== "js";
    for (const frame of found) frame.at = [...frame.at].map((place) => place ?? "(unknown line)").join(" or ");
    return found;
}

// The places of the calls in `f` that may be of `callee`, by its number or by its address, which can be that of any
// function of its type.
function calls_of({ bytes, imported, functions, places }, f, callee) {
    const calls = [];
    for (let at = f.start; callee !== undefined && at < f.end; at++) {
        if (!places.has(at)) continue;
        const [called] = number(bytes, at + 1);
        const may_be = bytes[at] === 0x11 ? callee === "js" || called === functions[callee - imported].type
            : callee === "js" ? called < imported : called === callee;
        if (may_be) calls.push(places.get(at));
    }
    return calls;
}

function print(found) {
    // The panic's line is that of the call from outside `std`.
    const start = found.findIndex((frame) => frame.name);
    const lines = [];
    for (const frame of start < 0 ? [] : found.slice(start)) {
        const last = lines.at(-1);
        if (last && last.name === frame.name && (!frame.name || last.at === frame.at)) last.count++;
        else lines.push({ ...frame, count: 1 });
    }
    const half = LINES / 2;
    const hidden = lines.length > LINES ? lines.splice(half, lines.length - LINES) : [];
    const width = Math.max(0, ...lines.map((line) => line.name?.length ?? 0));
    const shown = lines.map(({ name, at, count }) => {
        if (!name) return `  … ${count} ${count === 1 ? "frame" : "frames"} in std\n`;
        return `  in ${name.padEnd(width)} ${at}${count > 1 ? ` × ${count}` : ""}\n`;
    });
    if (found.cut) shown.push("  … the browser left out the rest\n");
    if (hidden.length) shown.splice(half, 0, `  … ${hidden.reduce((sum, line) => sum + line.count, 0)} frames\n`);
    return shown.join("");
}
