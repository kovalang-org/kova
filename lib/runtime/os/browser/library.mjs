// The runtime for the calls above.
//
// Text and arrays are copied, each way, in a block of the module's memory: the number of bytes or items, which has
// 32 bits, and those from byte 8 on. Null is address 0. Addresses are unsigned (`>>> 0`), and a view of the memory is
// made anew each time, as a call may grow the memory, which empties older views.

const $file = new URL("./app.wasm", import.meta.url);
const $encoder = new TextEncoder();
// A `U+FEFF` at the start is text too.
const $decoder = new TextDecoder("utf-8", { ignoreBOM: true });

// What the browser itself knows of an array of numbers, whatever its class or its properties say.
const $arrays = Object.getPrototypeOf(Uint8Array.prototype);
const $known = (name) => {
    const { get } = Object.getOwnPropertyDescriptor($arrays, name);
    return (array) => get.call(array);
};
const $type_of = $known(Symbol.toStringTag);
// if library
const $length_of = $known("length");
// end

// The length of each text, a number of four bytes, then all of them.
function $packed(texts) {
    const parts = texts.map((text) => $encoder.encode(text));
    const lengths = Uint32Array.from(parts, (part) => part.length);
    const all = new Uint8Array(parts.reduce((sum, part) => sum + part.length, lengths.byteLength));
    all.set(new Uint8Array(lengths.buffer));
    let at = lengths.byteLength;
    for (const part of parts) {
        all.set(part, at);
        at += part.length;
    }
    return all;
}

let $module;

// The compiled module, for all that this page instantiates.
function $compile() {
    // One that failed, as without a network, is tried again by the next call.
    return $module ??= $load().catch((error) => {
        $module = undefined;
        throw error;
    });
}

// if development
// The module's bytes, for a panic's trace.
let $bytes;
// end

async function $load() {
    let bytes;
    // Node's `fetch` reads no files.
    const files = $file.protocol === "file:" && globalThis.process?.getBuiltinModule?.("node:fs/promises");
    if (files) {
        bytes = await files.readFile($file);
    } else {
        const response = await fetch($file);
        if (!response.ok) throw new Error(`${$file} can't be loaded: status ${response.status}`);
        // if release
        // Compiles as it loads, if the server says what it is.
        if (response.headers.get("Content-Type") === "application/wasm") return WebAssembly.compileStreaming(response);
        // end
        bytes = await response.arrayBuffer();
    }
    // if development
    $bytes = new Uint8Array(bytes);
    // end
    return WebAssembly.compile(bytes);
}

// One program: a module's memory and functions.
class $instance {
    wasm;
    // if library
    // Whether a call into it threw. It left its work half done, so there is no other.
    ended = false;
    // Whether one runs now.
    running = false;
    // end
    // What it said of its panic.
    said = "";
    // if throws
    // Where it puts the address of an error's block.
    thrown;
    // end
    // if calls
    page = new $page();
    // end
    // if tasks
    tasks = new Tasks((error) => { if (!this.ended) this.end(error); });
    // Those that haven't ended, by the address the module has for each.
    calls = new Map();
    // end
    // if program
    tasks = new Tasks();
    // end
    // By stream, the start of a line.
    lines = ["", "", ""];

    static async start() {
        const $ = new $instance();
        const decoders = [1, 2, 3].map(() => new TextDecoder());
        const { exports } = await WebAssembly.instantiate(await $compile(), { kova: {
            write(stream, at, count) {
                $.write(stream, decoders[stream - 1].decode($.view(Uint8Array, at, count), { stream: true }));
            },
            random(at, count) {
                crypto.getRandomValues($.view(Uint8Array, at, count));
            },
            monotonic: () => performance.now(),
            wall: () => Date.now(),
            // if calls
            // if events
            call: (at, given, list, number) => {
                const result = $.page.call($.wasm.memory, at, given, list, number);
                if ($.page.eventError) throw $.page.eventError;
                return result;
            },
            // else
            call: (at, given, list, number) => $.page.call($.wasm.memory, at, given, list, number),
            // end
            // end
            // if tasks
            ...$.tasks.imports,
            // Its result is read once the module has let go of the thread.
            ended: (at) => queueMicrotask(() => $.settle(at >>> 0)),
            // else
            // if library
            // What a program's tasks wait by, which a module asks for if it has a lock or a stop. Nothing waits in a
            // library: a call that would have to is a panic before it gets here.
            suspend() {},
            turn() {},
            timer() {},
            // else
            ...$.tasks.imports,
            // end
            // end
        } });
        $.wasm = exports;
        // if events
        $.page.running = exports.kova_page_running;
        // It may run inside a call by the program, whose result is still to be written, and grow the memory.
        $.page.filter = (test, event) => {
            const wanted = exports.kova_page_filter(test, event);
            $.page.see(exports.memory);
            return wanted;
        };
        $.page.views = new Set();
        // end
        // if tasks
        $.tasks.use(exports);
        // end
        // if waits
        $.page.tasks = $.tasks;
        // end
        // if library
        $.run(() => {
            exports.main(0, 0);
            // if throws
            $.thrown = exports.kovaRoom(0, 4) + 8;
            $.view(Uint32Array, $.thrown, 1)[0] = 0;
            // end
        });
        return $;
        // else
        try {
            // if test
            await test.open();
            test.status = await $.tasks.call(exports, "main", test.words.length, $.words(test.words));
            // else
            await $.tasks.call(exports, "main", 0, 0);
            // end
            // if events
            $.page.end();
            // end
            $.tasks.stop();
        } catch (error) {
            $.tasks.stop(error);
            throw $.failed(error);
        } finally {
            $.flush();
        }
        // end
    }

    // if test
    // Writes the arguments of `main`, as C has them, and gives the address of `argv`. They stand from address 16 on, the
    // far end of the stack: nothing else is there.
    words(words) {
        const texts = words.map((word) => $encoder.encode(`${word}\0`));
        const argv = 16;
        let at = argv + 4 * (texts.length + 1);
        const addresses = this.view(Uint32Array, argv, texts.length + 1);
        texts.forEach((text, i) => {
            addresses[i] = at;
            this.view(Uint8Array, at, text.length).set(text);
            at += text.length;
        });
        addresses[texts.length] = 0;
        return argv;
    }
    // end

    view(Type, at, count) {
        return new Type(this.wasm.memory.buffer, at >>> 0, count >>> 0);
    }

    // `stream` is 1 for output, 2 for errors, 3 for a panic, which is shown whole, with its trace.
    write(stream, text) {
        if (stream === 3) {
            this.said += text;
            return;
        }
        const lines = (this.lines[stream] + text).split("\n");
        this.lines[stream] = lines.pop();
        for (const line of lines) (stream === 1 ? console.log : console.error)(line);
    }

    // if program
    // Shows a last line that has no end, once the program has.
    flush() {
        for (const stream of [1, 2]) if (this.lines[stream] !== "") this.write(stream, "\n");
    }
    // end

    // The error for the page, once a call into the module threw `error`: a panic, or a stack that overflowed.
    failed(error) {
        // if test
        if (this.said !== "") test.panicked = this.said.replace("panic: ", "");
        // end
        const said = this.said.trimEnd() || `panic: ${error}`;
        // if development
        console.error(`${said}\n${trace(error, $bytes, said)}`.trimEnd());
        // else
        console.error(said);
        // end
        // if calls
        // What a function of `js.js` threw says more than the trap that ended the module.
        if (/^panic: `js::\w+` threw /.test(said)) error = this.page.threw;
        // end
        // if waits
        this.page.end();
        // end
        const panic = new Error(said.replace("panic: ", ""), { cause: error });
        panic.name = "Panic";
        return panic;
    }

    // if library
    // Calls the module. Whatever it throws ends it.
    run(call) {
        if (this.ended) throw new Error("this library has panicked, and can't go on: `instantiate()` gives a new one");
        // if tasks
        // A task may have called JavaScript.
        if (this.wasm.kova_page_inside() !== 0) throw new Error("the library runs just now, and called JavaScript: that returns first, and calls it later");
        // end
        // if calls
        // What it holds just now may not change.
        if (this.running) throw new Error("the library runs just now, and called `js.js`: that returns first, and calls it later");
        // else
        // What it holds just now may not change: only a function of the page's that stands in for one of the browser's,
        // as its own `console.log`, gets here.
        if (this.running) throw new Error("this library can't be called while it runs, as from a changed `console.log`");
        // end
        this.running = true;
        try {
            return call();
        } catch (error) {
            // if tasks
            throw this.end(error);
            // else
            this.ended = true;
            throw this.failed(error);
            // end
        } finally {
            this.running = false;
        }
    }

    // if tasks
    // Ends the library, as a call or a task of it threw `error`, and with it each call that waits.
    end(error) {
        this.ended = true;
        const panic = this.failed(error);
        this.tasks.stop(panic);
        for (const { leave, reject } of this.calls.values()) {
            leave();
            reject(panic);
        }
        this.calls.clear();
        return panic;
    }

    // Calls the function `name`, which waits: `start` calls its wrapper, which gives the address of the call, and `take`
    // reads the result there. `lent` has the objects that it borrows, and `changed` those that it may change.
    wait(name, signal, lent, changed, start, take) {
        if (!WebAssembly.promising) throw new Error(`\`${name}\` waits, which needs WebAssembly's JavaScript Promise Integration: a browser from Chrome 137, Firefox 153 or Safari 27 on has it`);
        signal?.throwIfAborted();
        const at = this.run(start) >>> 0;
        // if handles
        const loan = { name }, change = { name, alone: true };
        for (const object of lent) $object.lend(object, loan);
        for (const object of changed) $object.lend(object, change);
        // end
        // A page that aborts as it is told of a panic gets here too.
        const stop = () => { if (!this.ended) this.wasm.kovaStop(at); };
        signal?.addEventListener("abort", stop);
        const leave = () => {
            signal?.removeEventListener("abort", stop);
            // if handles
            for (const object of lent) $object.take_back(object, loan);
            for (const object of changed) $object.take_back(object, change);
            // end
        };
        const result = new Promise((resolve, reject) => this.calls.set(at, { take, signal, leave, resolve, reject }));
        this.tasks.start();
        return result;
    }

    // The call at `at` has ended. One whose signal has aborted gives that signal's reason, whatever it came to.
    settle(at) {
        const call = this.calls.get(at);
        // A panic was sooner.
        if (call === undefined) return;
        this.calls.delete(at);
        call.leave();
        let result, error;
        try {
            // if throws
            // Where `attempt` looks for an error.
            this.view(Uint32Array, this.thrown, 1)[0] = this.view(Uint32Array, at + 8, 1)[0];
            // end
            try {
                result = call.take(at);
            } catch (thrown) {
                error = thrown;
            }
            this.run(() => this.wasm.kovaEnd(at));
            if (call.signal?.aborted) {
                // if handles
                if (result instanceof $object) result.free();
                // end
                error = call.signal.reason;
            } else if (error === undefined) {
                return call.resolve(result);
            }
        } catch (panic) {
            error = panic;
        }
        call.reject(error);
    }

    // The number at `at`, of the kind that `Type` holds.
    number(Type, at) {
        return this.view(Type, at, 1)[0];
    }

    // end
    // if throws
    // Calls a function that can fail, with the error `name`.
    attempt(name, call) {
        const result = this.run(call);
        const block = this.view(Uint32Array, this.thrown, 1);
        if (block[0] === 0) return result;
        const error = new Error(this.run(() => this.read_text(block[0])));
        this.view(Uint32Array, this.thrown, 1)[0] = 0;
        error.name = name;
        throw error;
    }

    // end
    // The address of a new block, which the function that is called frees.
    block(Type, items, count) {
        const length = $length_of(items);
        const at = this.wasm.kovaRoom(count, length * Type.BYTES_PER_ELEMENT);
        this.view(Type, at + 8, length).set(items);
        return at;
    }

    array(Type, items) {
        return items == null ? 0 : this.block(Type, items, $length_of(items));
    }

    // if text_input
    // Up to three UTF-8 bytes per UTF-16 code unit, even for a lone surrogate.
    short = new Uint8Array(3 * 64);

    text(text) {
        if (text == null) return 0;
        if (3 * text.length > this.short.length) return this.array(Uint8Array, $encoder.encode(text));

        // A new array costs more than a short copy. Let the browser handle all but ASCII.
        const bytes = this.short;
        let count = text.length;
        for (let i = 0; i < count; i++) {
            const c = text.charCodeAt(i);
            if (c > 127) {
                count = $encoder.encodeInto(text, bytes).written;
                break;
            }
            bytes[i] = c;
        }
        const at = this.wasm.kovaRoom(count, count);
        const to = this.view(Uint8Array, at + 8, count);
        for (let i = 0; i < count; i++) to[i] = bytes[i];
        return at;
    }

    // end
    // if texts
    texts(texts) {
        return texts == null ? 0 : this.block(Uint8Array, $packed(texts), texts.length);
    }

    // end
    // Copies what the block at `at` holds, and frees it.
    read_array(Type, at) {
        if (at === 0) return null;
        const items = this.view(Type, at + 8, this.view(Uint32Array, at, 1)[0]).slice();
        this.wasm.kovaFree(at);
        return items;
    }

    read_text(at) {
        if (at === 0) return null;
        const text = $decoder.decode(this.view(Uint8Array, at + 8, this.view(Uint32Array, at, 1)[0]));
        this.wasm.kovaFree(at);
        return text;
    }

    // if texts
    read_texts(at) {
        if (at === 0) return null;
        const lengths = this.view(Uint32Array, at + 8, this.view(Uint32Array, at, 1)[0]);
        let start = at + 8 + lengths.byteLength;
        const texts = Array.from(lengths, (length) => $decoder.decode(this.view(Uint8Array, (start += length) - length, length)));
        this.wasm.kovaFree(at);
        return texts;
    }

    // end
    // if handles
    object(Class, at) {
        return at === 0 ? null : new Class(this, at);
    }
    // end
    // end
}

// if library
// if handles
// if development
// Tells of an object that nobody holds any more and nobody freed. It may come late, or never.
const $forgotten = new FinalizationRegistry(({ name, instance }) => {
    if (instance.deref()?.ended === false) {
        console.warn(`an object of the class ${name} was never freed: call its \`free()\` once it isn't needed`);
    }
});

// end
// A struct of the library's: its address, until it is freed or given up.
class $object {
    #Class;
    #instance;
    #at;
    // if tasks
    // The calls that have it and haven't ended.
    #loans = [];
    // end

    constructor(instance, at) {
        if (!(instance instanceof $instance)) {
            throw new TypeError(`only the library makes an object of the class ${new.target.name}`);
        }
        this.#Class = new.target;
        this.#instance = instance;
        this.#at = at;
        // if development
        $forgotten.register(this, { name: new.target.name, instance: new WeakRef(instance) }, this);
        // end
    }

    // Does nothing if the object is freed already, or given up.
    free() {
        if (!(#at in this)) $refuse(this, "this", "an object that the library made");
        const instance = this.#instance;
        if (this.#at === 0 || instance.ended) return;
        // if tasks
        $object.check_loans(this, "the object", true);
        // end
        instance.run(() => instance.wasm[this.#Class.drop]($object.take(this)));
    }

    // if tasks
    // `alone`: nothing else may have it meanwhile, as it is changed, given up or freed.
    static check_loans(value, name, alone) {
        const loan = value.#loans.find((loan) => alone || loan.alone);
        if (loan) throw new TypeError(`${name} is in use by a call of \`${loan.name}\` that hasn't ended: \`await\` that first`);
    }

    static lend(object, loan) {
        object?.#loans.push(loan);
    }

    static take_back(object, loan) {
        object?.#loans.splice(object.#loans.indexOf(loan), 1);
    }

    static check(value, Class, name, instance, alone) {
    // else
    static check(value, Class, name, instance) {
    // end
        // Not `instanceof`, which believes a proxy, and a prototype that was changed.
        if (Object(value) !== value || !(#at in value) || value.#Class !== Class) $refuse(value, name, `an object of the class ${Class.name}`);
        if (value.#instance !== instance) {
            throw new TypeError(`\`${name}\` is of another \`instantiate()\`, whose memory this one can't read`);
        }
        if (value.#at === 0) {
            throw new TypeError(`\`${name}\` can't be used any more: it was freed, or given to a function that keeps it`);
        }
        // if tasks
        $object.check_loans(value, `\`${name}\``, alone);
        // end
    }

    static at(object) {
        return object == null ? 0 : object.#at;
    }

    // Its address, for a function that keeps it.
    static take(object) {
        if (object == null) return 0;
        const at = object.#at;
        object.#at = 0;
        // if development
        $forgotten.unregister(object);
        // end
        return at;
    }
}
if (Symbol.dispose) $object.prototype[Symbol.dispose] = $object.prototype.free;

// end
// Checks of arguments, all before the first is used.

function $refuse(value, name, wanted) {
    let shown = typeof value;
    if (value == null || shown === "number" || shown === "boolean") shown = `${value}`;
    else if (shown === "bigint") shown = `${value}n`;
    else if (shown === "object") shown = `an object of the class ${value.constructor?.name}`;
    else shown = `a ${shown}`;
    if (shown === wanted) {
        shown = "a proxy of such an object, as a framework makes for its state, or from another copy of app.js";
        wanted = `the object itself (${wanted})`;
    }
    throw new TypeError(`\`${name}\` is ${shown}, and has to be ${wanted}`);
}

function $check_integer(value, name, least, most) {
    if (!Number.isInteger(value) || value < least || value > most) {
        $refuse(value, name, `a whole number from ${least} to ${most}`);
    }
}

function $check_bigint(value, name, least, most) {
    if (typeof value !== "bigint" || value < least || value > most) {
        $refuse(value, name, `a bigint from ${least}n to ${most}n`);
    }
}

function $check_type(value, name, type) {
    if (typeof value !== type) $refuse(value, name, `a ${type}`);
}

function $check_array(value, name, Type) {
    if (!ArrayBuffer.isView(value) || $type_of(value) !== Type.name) $refuse(value, name, `a ${Type.name}`);
    try {
        $arrays.keys.call(value);
    } catch {
        throw new TypeError(`\`${name}\` is a ${Type.name} whose memory was given away, as to a worker, or shrunk`);
    }
}

// if texts
// Gives a copy: the array may run code of the page's when it is read, which has to be over before the other checks.
function $check_texts(value, name) {
    if (!Array.isArray(value)) $refuse(value, name, "an array of strings");
    const texts = Array.from(value);
    texts.forEach((text, i) => $check_type(text, `${name}[${i}]`, "string"));
    return texts;
}

// end
// if tasks
function $check_signal(value, name) {
    if (value == null) return;
    try {
        Object.getOwnPropertyDescriptor(AbortSignal.prototype, "aborted").get.call(value);
    } catch {
        $refuse(value, name, "an AbortSignal");
    }
}

// end
// if handles
// `a` is changed or kept, which leaves nothing for `b` to read.
function $check_apart(a, name, b, other) {
    if (a != null && a === b) throw new TypeError(`\`${name}\` and \`${other}\` are the same object`);
}
// end
// end
