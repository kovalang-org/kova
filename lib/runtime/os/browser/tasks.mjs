// JavaScript's half of tasks that wait (`tasks.h`): the promises that hold their stacks, a timer, and the page's
// turns. It has no order of its own: the program says which stack goes on. Beside C `emscripten.js` has the class too,
// from its first line here to the end of the file.

export class Tasks {
    // What the program imports.
    imports = {
        suspend: WebAssembly.Suspending
            ? new WebAssembly.Suspending((stack, next) => this.suspend(stack, next))
            : () => { throw new Error("this program waits, which needs WebAssembly's JavaScript Promise Integration: a browser from Chrome 137, Firefox 153 or Safari 27 on has it"); },
        turn: () => {
            // Node's: there a message comes before every timer.
            if (globalThis.setImmediate) {
                setImmediate(() => this.#run(0));
                return;
            }
            if (this.#turns === undefined) {
                // A timer would come 4 ms later, and `scheduler.yield` before the page's own timers.
                this.#turns = new MessageChannel();
                this.#turns.port1.onmessage = () => this.#run(0);
            }
            this.#turns.port2.postMessage(0);
        },
        // Beside C alone: before the page is drawn next.
        frame: () => {
            if (globalThis.requestAnimationFrame) requestAnimationFrame(() => this.#run(2));
            else setTimeout(() => this.#run(2));
        },
        timer: (ms) => {
            clearTimeout(this.#timer);
            // if waits
            if (ms === 0) return;
            // end
            // One that comes early is set again by the program. One for longer than this ends at once.
            this.#timer = setTimeout(() => this.#run(1), Math.min(Math.ceil(ms), 2 ** 31 - 1));
        },
    };
    #exports;
    #enter;
    // By stack, how it goes on.
    #waiting = new Map();
    #turns;
    #timer;
    #over = false;
    // if tasks
    // Told of the error that ends the program, if none of its calls throws it.
    #ended;

    constructor(ended) { this.#ended = ended; }

    // Lets the calls go on that the page has just made and waits for.
    start() {
        try {
            this.#go(this.#exports.kova_page_called());
        } catch (error) {
            this.stop(error);
        }
    }
    // end

    // Calls `name` of the instance's exports, `main`, which may wait. Gives a promise of its result, or
    // of what it or any task threw, which ends the program.
    async call(exports, name, ...args) {
        this.use(exports);
        // One that can't wait needs nothing of the browser.
        exports.kova_page_begin?.();
        if (exports.kova_page_task === undefined || !WebAssembly.promising) return exports[name](...args);
        return WebAssembly.promising(exports[name])(...args);
    }

    // What a program that waits is entered by: `kova_page_task` and `kova_page_turn`.
    use(exports) {
        if (this.#exports) return;
        this.#exports = exports;
        if (exports.kova_page_task && WebAssembly.promising) this.#enter = WebAssembly.promising(exports.kova_page_task);
    }

    // The end of the program, by an error of a call into it or without one. No task goes on; the browser keeps the
    // stack of one that is left waiting for ever, so each ends by an error, which runs nothing of the program.
    stop(error = new Error("the program has ended")) {
        if (this.#over) return;
        this.#over = true;
        clearTimeout(this.#timer);
        this.#turns?.port1.close();
        for (const { reject } of this.#waiting.values()) reject(error);
        this.#waiting.clear();
        // if tasks
        this.#ended?.(error);
        // end
    }

    // if waits
    // An answer from JavaScript may let a waiting stack go on in this turn.
    came(place) {
        if (this.#over) return;
        try {
            this.#go(this.#exports.kova_page_came(place));
        } catch (error) {
            this.stop(error);
        }
    }

    // end
    // Holds the call that waits until its `stack` is named again, and lets `next` go on.
    suspend(stack, next) {
        const held = new Promise((resolve, reject) => { this.#waiting.set(stack, { resolve, reject }); });
        this.#go(next);
        return held;
    }

    #go(next) {
        if (next === 0 || this.#over) return;
        const waiting = this.#waiting.get(next);
        if (waiting !== undefined) {
            this.#waiting.delete(next);
            waiting.resolve();
            return;
        }
        // Not from within the call that names it: that has yet to leave its stack.
        queueMicrotask(() => {
            if (!this.#over) this.#enter(next).then((after) => this.#go(after), (error) => this.stop(error));
        });
    }

    #run(timer) {
        if (this.#over) return;
        try {
            this.#go(this.#exports.kova_page_turn(timer));
        } catch (error) {
            this.stop(error);
        }
    }
}
