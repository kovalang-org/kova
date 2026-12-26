// What was aborted and cancelled, in order.
export const ended = [];
export const race = Promise.withResolvers();
export const started = Promise.withResolvers();
export const longStarted = Promise.withResolvers();

/** @param {string} name @param {AbortSignal} signal @returns {Promise<string>} */
export function title(name, signal) {
    if (name === "race") {
        started.resolve(signal);
        return race.promise;
    }
    if (name === "bad") return Promise.reject(new RangeError("no such name"));
    return new Promise((resolve, reject) => {
        if (name !== "never") setTimeout(resolve, 2, `title of ${name}`);
        signal.addEventListener("abort", () => { ended.push(`title of ${name}: ${signal.reason.name}`); reject(signal.reason); });
    });
}

/** @param {string} name @param {number} count @returns {ReadableStream<string>} */
export function lines(name, count) {
    let i = 0, timer;
    const stream = new ReadableStream({
        start(out) {
            timer = setInterval(() => {
                if (i === count) { clearInterval(timer); out.close(); } else out.enqueue(name === "wrong" ? 5 : `${name} ${i++}`);
            }, 1);
        },
        cancel() { clearInterval(timer); ended.push(`lines of ${name}`); },
    });
    if (name === "long") longStarted.resolve(stream);
    return stream;
}

export const waiting = {};

/** @returns {Promise<void>} */
export function rejection() {
    return new Promise((_, reject) => waiting.rejection.resolve(reject));
}
