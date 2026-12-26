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

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    small(a: number, b: number, c: number, d: number, e: number, f: number, options?: { signal?: AbortSignal }): Promise<Float64Array<ArrayBuffer>>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    i8_back(x: number, options?: { signal?: AbortSignal }): Promise<number>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    u32_back(x: number, options?: { signal?: AbortSignal }): Promise<number>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    i64_back(x: bigint, options?: { signal?: AbortSignal }): Promise<bigint>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    u64_back(x: bigint, options?: { signal?: AbortSignal }): Promise<bigint>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    f32_back(x: number, options?: { signal?: AbortSignal }): Promise<number>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    f64_back(x: number, options?: { signal?: AbortSignal }): Promise<number>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    bool_back(x: boolean, options?: { signal?: AbortSignal }): Promise<boolean>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    text_back(x: string, options?: { signal?: AbortSignal }): Promise<string>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    bytes_back(x: Uint8Array, options?: { signal?: AbortSignal }): Promise<Uint8Array<ArrayBuffer>>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    texts_back(x: string[], options?: { signal?: AbortSignal }): Promise<string[]>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    maybe_i32(x: number | null, options?: { signal?: AbortSignal }): Promise<number | null>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    maybe_u64(x: bigint | null, options?: { signal?: AbortSignal }): Promise<bigint | null>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    maybe_bool(x: boolean | null, options?: { signal?: AbortSignal }): Promise<boolean | null>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    maybe_text(x: string | null, options?: { signal?: AbortSignal }): Promise<string | null>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    maybe_numbers(x: Float64Array | null, options?: { signal?: AbortSignal }): Promise<Float64Array<ArrayBuffer> | null>;

    /**
     * `signal` is a parameter of its own here.
     * @param a can't be freed or given up until the call has ended.
     * @param b can't be freed or given up until the call has ended.
     * @param c is given up: it can't be used after the call.
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     */
    many(signal: boolean, a: Store | null, b: Store, c: Store | null, options?: { signal?: AbortSignal }): Promise<number>;

    /**
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     * @throws an `Error` with the name "IoError".
     */
    sleep(ms: number, options?: { signal?: AbortSignal }): Promise<void>;

    /**
     * Fails with an error of its own if it is stopped.
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     * @throws an `Error` with the name "Trouble".
     */
    late(ms: number, options?: { signal?: AbortSignal }): Promise<Store>;

    /**
     * Gives what it has, stopped or not.
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     */
    stubborn(ms: number, options?: { signal?: AbortSignal }): Promise<Store>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    stopped(options?: { signal?: AbortSignal }): Promise<boolean>;

    /**
     * Computes until it is stopped, and never waits: asking gives the page its turns.
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     */
    compute(options?: { signal?: AbortSignal }): Promise<number>;

    /**
     * Reads the notes before and after a wait.
     * @param store can't be freed or given up until the call has ended.
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     */
    read_twice(store: Store, ms: number, options?: { signal?: AbortSignal }): Promise<number>;

    /**
     * @param store can't be freed or given up until the call has ended.
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     */
    note_later(store: Store, text: string, options?: { signal?: AbortSignal }): Promise<void>;

    /**
     * @param store is given up: it can't be used after the call.
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     */
    note_all(store: Store, texts: string[], options?: { signal?: AbortSignal }): Promise<Store>;

    /**
     * Only one at a time gets past the lock, and each holds it while it waits.
     * @param store can't be freed or given up until the call has ended.
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     */
    count_up(store: Store, options?: { signal?: AbortSignal }): Promise<number>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    sum(n: number, options?: { signal?: AbortSignal }): Promise<number>;

    /**
     * Tasks that start tasks, three for each: 40 for a depth of 3.
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     */
    deep(depth: number, options?: { signal?: AbortSignal }): Promise<number>;

    /**
     * Never waits for a time, and gives the page its turns.
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     * @throws an `Error` with the name "IoError".
     */
    spin(options?: { signal?: AbortSignal }): Promise<void>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    fail_later(ms: number, options?: { signal?: AbortSignal }): Promise<number>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    fail_in_task(ms: number, options?: { signal?: AbortSignal }): Promise<number>;

    fail_now(at: number): number;

    /**
     * @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends.
     * @throws an `Error` with the name "IoError".
     */
    say(text: string, options?: { signal?: AbortSignal }): Promise<void>;

    /** @param options Pass `{ signal }` to stop the call. The promise rejects with the signal's reason once the call ends. */
    open_page(name: string, options?: { signal?: AbortSignal }): Promise<Page>;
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
