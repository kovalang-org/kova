// `follow.mjs DIRECTORY`: calls the library `follow`, whose exports wait for what its `js.js` gives.
import { deepEqual, equal, rejects } from "node:assert/strict";

const [directory] = process.argv.slice(2);
const { instantiate } = await import(`${directory}/app.js`);
const { ended, longStarted, race, started, waiting } = await import(`${directory}/js/follow/js.js`);
const after = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
// What was stopped since the last look. A stream is cancelled soon, and not at once.
const stopped = async () => { await after(5); return ended.splice(0); };

const lib = await instantiate();
const all = lib.new_seen(), other = lib.new_seen();
deepEqual(await Promise.all([lib.follow(all, "a", 3), lib.follow(other, "b", 40)]), [4, 41]);
deepEqual(lib.lines(all), ["title of a", "a 0", "a 1", "a 2"]);
equal(lib.lines(other)[40], "b 39");
await rejects(lib.follow(all, "bad", 1), /RangeError: no such name/);
deepEqual(await stopped(), []);

// The page's signal ends a wait for a promise, whose function has a signal of its own.
{
    const control = new AbortController(), seen = lib.new_seen();
    const call = lib.follow(seen, "never", 1, { signal: control.signal });
    await after(3);
    control.abort();
    await rejects(call, { name: "AbortError" });
    deepEqual(await stopped(), ["title of never: AbortError"]);
    deepEqual(lib.lines(seen), []);
}

// An answer and a stop in the same turn. The function ignores its signal and even gives a wrong type:
// no task should take that answer, or panic over it.
{
    const control = new AbortController(), seen = lib.new_seen();
    const call = lib.follow(seen, "race", 1, { signal: control.signal });
    const signal = await started.promise;
    race.resolve(5);
    control.abort();
    await rejects(call, { name: "AbortError" });
    equal(signal.aborted, true);
    deepEqual(lib.lines(seen), []);
}

// A stop wins even if the rejection has already woken the task.
for (const stopFirst of [false, true]) {
    const control = new AbortController(), seen = lib.new_seen();
    waiting.rejection = Promise.withResolvers();
    const call = lib.observe(seen, { signal: control.signal });
    const reject = await waiting.rejection.promise;
    const reason = new Error("from the page");
    if (stopFirst) control.abort(reason);
    reject(new DOMException("from JavaScript", "TimeoutError"));
    if (!stopFirst) {
        await Promise.resolve(); // Run the rejection handler, not the task it wakes.
        control.abort(reason);
    }
    await rejects(call, error => error === reason);
    deepEqual(lib.lines(seen), ["cancelled"]);
}

// And one for a stream, which is cancelled. The other call goes on.
{
    const control = new AbortController(), seen = lib.new_seen(), others = lib.new_seen();
    const call = lib.follow(seen, "long", 1e9, { signal: control.signal }), beside = lib.follow(others, "beside", 30);
    const stream = await longStarted.promise;
    equal(stream.locked, true);
    control.abort(new Error("the page was left"));
    await rejects(call, { message: "the page was left" });
    equal(lib.lines(seen)[0], "title of long");
    equal(stream.locked, false);
    equal(await beside, 31);
    deepEqual(await stopped(), ["lines of long"]);
}

// A panic in one call ends each, and all that they wait for.
{
    const error = console.error;
    console.error = () => {};
    const calls = [["never", 1], ["long", 1e9], ["wrong", 1]].map(([name, count]) => lib.follow(lib.new_seen(), name, count));
    for (const { reason } of await Promise.allSettled(calls)) {
        equal(reason?.name, "Panic");
        equal(reason.message.split("\n")[0].replace(/ at .*/, ""), "`js::lines` gave a value of the type number, and its JSDoc says `string`");
    }
    console.error = error;
    deepEqual((await stopped()).sort(), ["lines of long", "lines of wrong", "title of never: AbortError"]);
}
