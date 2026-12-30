// The types of app.js, the library `table`, written by `kova build`.
/// <reference lib="esnext.disposable" />

/**
 * Loads the library, whose module is app.wasm, beside app.js. Each call gives a program of its own, with its
 * own memory. A panic ends one: every later call of it throws, and another `instantiate()` gives a new one.
 */
export function instantiate(): Promise<Library>;

/** What the library offers. */
export interface Library {
    u8_back(x: number): number;

    i8_back(x: number): number;

    u16_back(x: number): number;

    i16_back(x: number): number;

    u32_back(x: number): number;

    i32_back(x: number): number;

    usize_back(x: number): number;

    isize_back(x: number): number;

    u64_back(x: bigint): bigint;

    i64_back(x: bigint): bigint;

    f32_back(x: number): number;

    f64_back(x: number): number;

    bool_back(x: boolean): boolean;

    text_back(x: string): string;

    text_kept(x: string): string;

    maybe_u8(x: number | null): number | null;

    maybe_u32(x: number | null): number | null;

    maybe_i64(x: bigint | null): bigint | null;

    maybe_u64(x: bigint | null): bigint | null;

    maybe_f32(x: number | null): number | null;

    maybe_f64(x: number | null): number | null;

    maybe_bool(x: boolean | null): boolean | null;

    maybe_text(x: string | null): string | null;

    maybe_bytes(x: Uint8Array | null): Uint8Array<ArrayBuffer> | null;

    maybe_texts(x: string[] | null): string[] | null;

    bytes_back(x: Uint8Array): Uint8Array<ArrayBuffer>;

    i8s_back(x: Int8Array): Int8Array<ArrayBuffer>;

    u16s_back(x: Uint16Array): Uint16Array<ArrayBuffer>;

    i16s_back(x: Int16Array): Int16Array<ArrayBuffer>;

    u32s_back(x: Uint32Array): Uint32Array<ArrayBuffer>;

    i32s_back(x: Int32Array): Int32Array<ArrayBuffer>;

    usizes_back(x: Uint32Array): Uint32Array<ArrayBuffer>;

    isizes_back(x: Int32Array): Int32Array<ArrayBuffer>;

    u64s_back(x: BigUint64Array): BigUint64Array<ArrayBuffer>;

    i64s_back(x: BigInt64Array): BigInt64Array<ArrayBuffer>;

    f32s_back(x: Float32Array): Float32Array<ArrayBuffer>;

    f64s_back(x: Float64Array): Float64Array<ArrayBuffer>;

    texts_back(x: string[]): string[];

    /** The array is the function's, to grow. */
    bytes_kept(x: Uint8Array, more: number): Uint8Array<ArrayBuffer>;

    doubles_kept(x: Float64Array): Float64Array<ArrayBuffer>;

    texts_kept(x: string[]): string[];

    new_counter(start: number): Counter;

    maybe_counter(some: boolean): Counter | null;

    count(counter: Counter): number;

    count_or(counter: Counter | null, default_: number): number;

    /** Adds `by`, and says why. */
    add(counter: Counter, by: number, why: string): void;

    /** @param from is given up: it can't be used after the call. */
    move_into(to: Counter, from: Counter): void;

    same(a: Counter, b: Counter): boolean;

    /** @param counter is given up: it can't be used after the call. */
    finish(counter: Counter): string[];

    /** @param counter is given up: it can't be used after the call. */
    finish_maybe(counter: Counter | null): number;

    /** @throws an `Error` with the name "Trouble". */
    check(text: string): void;

    /** @throws an `Error` with the name "Trouble". */
    length(text: string): number;

    /** @throws an `Error` with the name "Trouble". */
    maybe_length(text: string): bigint | null;

    /** @throws an `Error` with the name "Trouble". */
    is_long(text: string): boolean;

    /** @throws an `Error` with the name "DecodeError". */
    parsed(text: string): Uint8Array<ArrayBuffer>;

    /** @throws an `Error` with the name "Trouble". */
    counter_of(text: string): Counter;

    /** @throws an `Error` with the name "Trouble". */
    maybe_counter_of(text: string): Counter | null;

    /** @throws an `Error` with the name "Trouble". */
    words(text: string): string[];

    /** Panics unless `i` is 0, 1 or 2. */
    at(i: number): number;

    deep(n: number): number;

    /**
     * Words that JavaScript keeps, as the function's name and a parameter's, which still differ from
     * the others.
     */
    delete(new_: number, class__: number, class_: number): number;

    add_all(counter: Counter, whys: string[]): void;

    /**
     * The regular expression has a lock, and the stop could wake a task, so the module has the code of
     * waits.
     */
    has_digit(text: string): boolean;

    /** Holds an exported *\/ comment's end. */
    area(shape: Square): number;

    /** @throws an `Error` with the name "Told". */
    failed(text: string): void;

    square(side: number): Square;

    "new"(await: boolean): boolean;
}

/** A count that JavaScript holds. Free it. */
export class Counter {
    #private;
    private constructor();
    /**
     * Drops the object. JavaScript doesn't do that by itself, so one that isn't freed takes its memory for
     * good. Does nothing if it is freed already, or was given up.
     */
    free(): void;
    [Symbol.dispose](): void;
}

/** A shape of another module. */
export class Square {
    #private;
    private constructor();
    /**
     * Drops the object. JavaScript doesn't do that by itself, so one that isn't freed takes its memory for
     * good. Does nothing if it is freed already, or was given up.
     */
    free(): void;
    [Symbol.dispose](): void;
}
