// Kova's calls of the functions of `js.js`. `$calls` above has a list for each package, by number, and `$` here is one
// program's page.
//
// An argument is a number of eight bytes in the program's memory: text and an array are the address and the length, of
// which the page makes a copy. A result goes back the same way, but of text and an array only the length: Kova asks
// for the bytes once it has a place for them. The number after a result is 1 if it is null.
// if waits
//
// A promise and a stream stay here too, by a number, and what they give goes to Kova as it asks. Where nothing came
// yet its task waits, and has said by which address it is woken. An answer nobody waits for any more is dropped here.
// end

const $calls = [];

// Says what a function gave in place of what its JSDoc says.
class $WrongResult {
    constructor(value, wanted) {
        const type = value == null ? `${value}` : Array.isArray(value) ? "an array"
            : value instanceof Promise ? "a promise" : `a value of the type ${typeof value}`;
        this.message = `gave ${type}, and its JSDoc says ${wanted}`;
    }
}

function $want(value, type) {
    if (typeof value !== type) throw new $WrongResult(value, `\`${type}\``);
}

// The name and the message of whatever was thrown.
function $told(error) {
    try {
        return [String(error?.name ?? "Error"), String(error?.message ?? error)];
    } catch {
        return ["Error", "a value without a text was thrown"];
    }
}

const $NONE = 0xFFFFFFFF;

// if waits
// The end of a stream nobody reads. What it throws concerns nobody either.
async function $cancel(stream) {
    try { await stream.cancel(); } catch {}
}

// What gives a result later, once or many times.
class $source {
    #page;
    // Puts a value where Kova reads it.
    #give;
    values = [];
    // Set at the end: nothing, or what it failed with.
    ended;
    // What the task that waits is woken by, 0 if none does.
    #place = 0;

    constructor(page, give) {
        this.#page = page;
        this.#give = give;
    }

    came(value) {
        this.values.push(value);
        this.#wake();
    }

    end(ended) {
        this.ended = ended;
        this.#wake();
    }

    #wake() {
        const place = this.#place;
        this.#place = 0;
        if (place !== 0) this.#page.tasks.came(place);
    }

    // Gives the next value, or notes where to say that there is one. The number after a result is 2 then, and this true.
    next(to, place) {
        if (this.values.length !== 0) {
            this.#give(to, this.values.shift());
            return false;
        }
        if (this.ended === undefined) {
            this.#place = place;
        } else if ("error" in this.ended) {
            throw this.ended.error;
        }
        const pending = this.ended === undefined;
        this.#page.words[2 * to + 2] = pending ? 2 : 1;
        return pending;
    }

    // Kova waits no longer.
    leave() { this.#place = 0; }

    // An unanswered promise may live forever. Don't keep the program with it.
    detach() {
        this.#place = 0;
        this.#page = this.#give = undefined;
        this.values = null;
    }

    // Lets go of `object` with the program, if it is one of these.
    static drop(object) {
        if (Object(object) !== object || !(#place in object)) return;
        if (object instanceof $promise) object.leave(10);
        else object.cancel();
    }
}

class $promise extends $source {
    // It may give a stream, which has to be cancelled if nobody takes it.
    #streams;
    #abort;

    constructor(page, give, promise, streams, abort) {
        super(page, give);
        this.#streams = streams;
        this.#abort = abort;
        Promise.resolve(promise).then((value) => {
            if (this.values) this.came(value);
            else if (this.#streams && value != null) $cancel(value);
        }, (error) => { if (this.values) this.end({ error }); });
    }

    // `why` is 10 for a stop and 11 for a time limit.
    leave(why) {
        if (this.#streams && this.values[0] != null) $cancel(this.values[0]);
        this.detach();
        this.#abort?.abort(why === 11 ? new DOMException("the time limit has passed", "TimeoutError") : new DOMException("the call was stopped", "AbortError"));
        this.#abort = undefined;
    }
}

class $stream extends $source {
    #reader;

    // A failed stream loses unread values. Read ahead, but only one chunk for a response.
    #ahead;

    constructor(page, give, reader, ahead = 1000) {
        super(page, give);
        this.#reader = reader;
        this.#ahead = ahead;
        this.#read();
    }

    async #read() {
        try {
            while (this.values.length < this.#ahead) {
                const { done, value } = await this.#reader.read();
                if (!this.values) return;
                if (done) return this.end({});
                this.came(value);
            }
        } catch (error) {
            this.end({ error });
        }
    }

    next(to, place) {
        // Only a full queue stopped the reader. Restart it when the first slot opens.
        const full = this.values.length === this.#ahead;
        const pending = super.next(to, place);
        if (full) this.#read();
        return pending;
    }

    cancel() {
        this.detach();
        $cancel(this.#reader);
        this.#reader.releaseLock();
    }
}

// end
class $page {
    // What Kova holds, by the number it has for it.
    objects = [null];
    free = [];
    // The bytes of the last result, until Kova takes them.
    kept;
    // What a function threw last, the cause of a panic that says so.
    threw;
    // Where a short text is encoded: an array of its own costs the browser more than the text.
    short = new Uint8Array(1024);
    // The memory, by eight bytes, four and one. A memory that grew has a new buffer.
    // if emscripten
    heap;
    get floats() { return this.heap.floats; }
    get longs() { return this.heap.longs; }
    get words() { return this.heap.words; }
    get bytes() { return this.heap.bytes; }
    // else
    floats = new Float64Array();
    longs;
    words;
    bytes;
    // end

    // if waits
    // What wakes the task that waits.
    tasks;

    // end
    // if events
    views = new Set();
    // end
    // 0 if the function gave a result, 1 if it threw, and 2 if it gave a wrong one.
    call(memory, at, given, list, number) {
        // if emscripten
        this.heap = memory;
        // else
        this.see(memory);
        // end
        const to = given >>> 3;
        try {
            $calls[list][number](this, at >>> 3, to);
            return 0;
        } catch (error) {
            if (error instanceof $WrongResult) {
                this.give_texts(to, [error.message]);
                return 2;
            }
            this.threw = error;
            this.give_texts(to, $told(error));
            return 1;
        // if events
        } finally {
            // Dispatch catches an exception from a filter. End the enclosing call too.
            if (this.eventError) throw this.eventError;
        // end
        }
    }

    // if standalone
    see({ buffer }) {
        if (this.floats.buffer === buffer) return;
        this.floats = new Float64Array(buffer);
        this.longs = new BigInt64Array(buffer);
        this.words = new Uint32Array(buffer);
        this.bytes = new Uint8Array(buffer);
    }

    // end
    number_or_null(i) { return this.words[2 * i] === 0 ? null : this.floats[i + 1]; }
    bigint_or_null(i) { return this.words[2 * i] === 0 ? null : this.longs[i + 1]; }
    boolean(i) { return [false, true][this.words[2 * i]] ?? null; }
    object(i) { return this.objects[this.words[2 * i]]; }

    array(Type, i) {
        const count = this.words[2 * i + 1];
        return count === $NONE ? null : new Type(this.floats.buffer, this.words[2 * i], count).slice();
    }

    numbers(i) {
        const numbers = this.array(Float64Array, i);
        return numbers && Array.from(numbers);
    }

    text(i) { return this.read_text(this.words[2 * i], this.words[2 * i + 1]); }

    read_text(at, length) {
        if (length === $NONE) return null;
        return $decoder.decode(this.bytes.subarray(at, at + length));
    }

    // A `String` of Kova's is an address, a length and a capacity.
    texts(i) {
        const count = this.words[2 * i + 1];
        if (count === $NONE) return null;
        const first = this.words[2 * i] >>> 2;
        return Array.from({ length: count }, (_, k) => this.read_text(this.words[first + 3 * k], this.words[first + 3 * k + 1]));
    }

    // Puts a result at `to`, by the function of that name below.
    give_or_null(give, to, value, Type) {
        if (value == null) this.words[2 * to + 2] = 1;
        else this[give](to, value, Type);
    }

    give_number(to, value) {
        $want(value, "number");
        this.floats[to] = value;
    }

    give_bigint(to, value) {
        $want(value, "bigint");
        if (BigInt.asIntN(64, value) !== value) throw new $WrongResult(value, "`bigint`, which has 64 bits in Kova");
        this.longs[to] = value;
    }

    give_boolean(to, value) {
        $want(value, "boolean");
        this.words[2 * to] = value ? 1 : 0;
    }

    give_text(to, value) {
        $want(value, "string");
        const { read, written } = $encoder.encodeInto(value, this.short);
        this.keep(to, read === value.length ? this.short.subarray(0, written) : $encoder.encode(value), 0);
    }

    give_array(to, value, Type) {
        if (!ArrayBuffer.isView(value) || $type_of(value) !== Type.name) throw new $WrongResult(value, `\`${Type.name}\``);
        let items;
        try {
            // The browser's own view, whatever the array's properties say.
            items = new Type(value.buffer, value.byteOffset, value.length);
        } catch {
            throw new $WrongResult(value, `\`${Type.name}\`, whose memory is still there`);
        }
        this.keep(to, new Uint8Array(items.buffer, items.byteOffset, items.byteLength), items.length);
    }

    give_numbers(to, value) {
        if (!Array.isArray(value)) throw new $WrongResult(value, "`number[]`");
        const numbers = Array.from(value);
        for (const item of numbers) $want(item, "number");
        this.give_array(to, Float64Array.from(numbers), Float64Array);
    }

    give_texts(to, value) {
        if (!Array.isArray(value)) throw new $WrongResult(value, "`string[]`");
        const texts = Array.from(value);
        for (const item of texts) $want(item, "string");
        this.keep(to, $packed(texts), texts.length);
    }

    give_object(to, value) {
        if (value === null || typeof value !== "object" && typeof value !== "function" || value instanceof Promise) throw new $WrongResult(value, "an object");
        this.words[2 * to] = this.hold(value);
    }

    // if waits
    give_promise(to, value, give, streams, abort) {
        if (typeof value?.then !== "function") throw new $WrongResult(value, "a promise");
        this.words[2 * to] = this.hold(new $promise(this, give, value, streams, abort));
    }

    give_stream(to, value, give) {
        let reader;
        try {
            reader = ReadableStream.prototype.getReader.call(value);
        } catch {
            throw new $WrongResult(value, value?.locked ? "a stream that nothing else reads" : "a stream");
        }
        this.words[2 * to] = this.hold(new $stream(this, give, reader));
    }

    // The program has ended by a panic: what it still waited for or read is stopped.
    end() {
        // if events
        for (const view of this.views) view.end();
        // end
        this.objects.forEach($source.drop);
        this.objects.length = 0;
    }

    // end
    keep(to, bytes, count) {
        // if emscripten
        // Kova may grow this very heap to make room for the result before it asks for the bytes.
        if (bytes.buffer === this.bytes.buffer) bytes = bytes.slice();
        // end
        this.kept = bytes;
        this.words[2 * to] = bytes.length;
        this.words[2 * to + 1] = count;
    }

    hold(object) {
        const number = this.free.pop() ?? this.objects.length;
        this.objects[number] = object;
        return number;
    }
}

// The program's own, before those of the packages.
$calls[0] = [
    // Puts the kept bytes at the address `i`, by eight bytes.
    ($, i) => {
        $.bytes.set($.kept, 8 * i);
        $.kept = undefined;
    },
    // Another number for an object.
    ($, i, to) => { $.words[2 * to] = $.hold($.object(i)); },
    // Lets an object go.
    ($, i) => {
        const number = $.words[2 * i];
        $.objects[number] = undefined;
        $.free.push(number);
    },
    // if waits
    // The next value of a promise or a stream. A promise has one.
    ($, i, to) => {
        const source = $.object(i);
        let pending = false;
        try {
            pending = source.next(to, $.words[2 * i + 2]);
        } finally {
            if (!pending && source instanceof $promise) $calls[0][2]($, i);
        }
    },
    // The task no longer waits.
    ($, i) => {
        const source = $.object(i);
        source.leave($.words[2 * i + 2]);
        if (source instanceof $promise) $calls[0][2]($, i);
    },
    // A stream that Kova dropped.
    ($, i) => {
        $.object(i).cancel();
        $calls[0][2]($, i);
    },
    // end
];
