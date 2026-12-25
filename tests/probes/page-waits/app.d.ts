// The types of app.js, the library `waits`, written by `kova build`.
/// <reference lib="esnext.disposable" />

/**
 * Loads the library, whose module is app.wasm, beside app.js. Each call gives a program of its own, with its
 * own memory. A panic ends one: every later call of it throws, and another `instantiate()` gives a new one.
 */
export function instantiate(): Promise<Library>;

/** What the library offers. */
export interface Library {
    new_store(): Store;

    note(store: Store, text: string): void;

    notes(store: Store): string[];

    /** @param store is given up: it can't be used after the call. */
    finish(store: Store): number;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    small(a: number, b: number, c: number, d: number, e: number, f: number, signal?: AbortSignal | null): Promise<Float64Array<ArrayBuffer>>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    i8_back(x: number, signal?: AbortSignal | null): Promise<number>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    u32_back(x: number, signal?: AbortSignal | null): Promise<number>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    i64_back(x: bigint, signal?: AbortSignal | null): Promise<bigint>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    u64_back(x: bigint, signal?: AbortSignal | null): Promise<bigint>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    f32_back(x: number, signal?: AbortSignal | null): Promise<number>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    f64_back(x: number, signal?: AbortSignal | null): Promise<number>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    bool_back(x: boolean, signal?: AbortSignal | null): Promise<boolean>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    text_back(x: string, signal?: AbortSignal | null): Promise<string>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    bytes_back(x: Uint8Array, signal?: AbortSignal | null): Promise<Uint8Array<ArrayBuffer>>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    texts_back(x: string[], signal?: AbortSignal | null): Promise<string[]>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    maybe_i32(x: number | null, signal?: AbortSignal | null): Promise<number | null>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    maybe_u64(x: bigint | null, signal?: AbortSignal | null): Promise<bigint | null>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    maybe_bool(x: boolean | null, signal?: AbortSignal | null): Promise<boolean | null>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    maybe_text(x: string | null, signal?: AbortSignal | null): Promise<string | null>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    maybe_numbers(x: Float64Array | null, signal?: AbortSignal | null): Promise<Float64Array<ArrayBuffer> | null>;

    /**
     * `signal` is a parameter of its own here.
     * @param a can't be freed or given up until the call has ended.
     * @param b can't be freed or given up until the call has ended.
     * @param c is given up: it can't be used after the call.
     * @param signal_ stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     */
    many(signal: boolean, a: Store | null, b: Store, c: Store | null, signal_?: AbortSignal | null): Promise<number>;

    /**
     * @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     * @throws an `Error` with the name "IoError".
     */
    sleep(ms: number, signal?: AbortSignal | null): Promise<void>;

    /**
     * Fails with an error of its own if it is stopped.
     * @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     * @throws an `Error` with the name "Trouble".
     */
    late(ms: number, signal?: AbortSignal | null): Promise<Store>;

    /**
     * Gives what it has, stopped or not.
     * @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     */
    stubborn(ms: number, signal?: AbortSignal | null): Promise<Store>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    stopped(signal?: AbortSignal | null): Promise<boolean>;

    /**
     * Computes until it is stopped, and never waits: asking gives the page its turns.
     * @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     */
    compute(signal?: AbortSignal | null): Promise<number>;

    /**
     * Reads the notes before and after a wait.
     * @param store can't be freed or given up until the call has ended.
     * @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     */
    read_twice(store: Store, ms: number, signal?: AbortSignal | null): Promise<number>;

    /**
     * @param store can't be freed or given up until the call has ended.
     * @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     */
    note_later(store: Store, text: string, signal?: AbortSignal | null): Promise<void>;

    /**
     * @param store is given up: it can't be used after the call.
     * @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     */
    note_all(store: Store, texts: string[], signal?: AbortSignal | null): Promise<Store>;

    /**
     * Only one at a time gets past the lock, and each holds it while it waits.
     * @param store can't be freed or given up until the call has ended.
     * @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     */
    count_up(store: Store, signal?: AbortSignal | null): Promise<number>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    sum(n: number, signal?: AbortSignal | null): Promise<number>;

    /**
     * Tasks that start tasks, three for each: 40 for a depth of 3.
     * @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     */
    deep(depth: number, signal?: AbortSignal | null): Promise<number>;

    /**
     * Never waits for a time, and gives the page its turns.
     * @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     * @throws an `Error` with the name "IoError".
     */
    spin(signal?: AbortSignal | null): Promise<void>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    fail_later(ms: number, signal?: AbortSignal | null): Promise<number>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    fail_in_task(ms: number, signal?: AbortSignal | null): Promise<number>;

    fail_now(at: number): number;

    /**
     * @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended.
     * @throws an `Error` with the name "IoError".
     */
    say(text: string, signal?: AbortSignal | null): Promise<void>;

    /** @param signal stops the call as it aborts: the promise is rejected with its reason, once the call has ended. */
    open_page(name: string, signal?: AbortSignal | null): Promise<Page>;
}

/** Notes that several calls share. */
export class Store {
    #private;
    private constructor();
    /**
     * Drops the object. JavaScript doesn't do that by itself, so one that isn't freed takes its memory for
     * good. Does nothing if it is freed already, or was given up.
     */
    free(): void;
    [Symbol.dispose](): void;
}

export class Page {
    #private;
    private constructor();
    /**
     * Drops the object. JavaScript doesn't do that by itself, so one that isn't freed takes its memory for
     * good. Does nothing if it is freed already, or was given up.
     */
    free(): void;
    [Symbol.dispose](): void;
}
