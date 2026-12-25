// Kova's calls of the functions of `js.js`. `$calls` above has a list for each package, by number, and `$` here is one
// program's page.
//
// An argument is a number of eight bytes in the program's memory: text and an array are the address and the length, of
// which the page makes a copy. A result goes back the same way, but of text and an array only the length: Kova asks
// for the bytes once it has a place for them. The number after a result is 1 if it is null.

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
    floats = new Float64Array();
    longs;
    words;
    bytes;

    // 0 if the function gave a result, 1 if it threw, and 2 if it gave a wrong one.
    call(memory, at, given, list, number) {
        if (this.floats.buffer !== memory.buffer) {
            this.floats = new Float64Array(memory.buffer);
            this.longs = new BigInt64Array(memory.buffer);
            this.words = new Uint32Array(memory.buffer);
            this.bytes = new Uint8Array(memory.buffer);
        }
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
        }
    }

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

    keep(to, bytes, count) {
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
];
