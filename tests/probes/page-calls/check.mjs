// Asserts of `library`, in node: wrong results, throws, calls back into the module, objects let go, large arrays.
import assert from "node:assert/strict";

const { instantiate } = await import(`${process.argv[2]}/app.js`);
const js = await import(`${process.argv[2]}/js/library/js.js`);
const said = [];
console.error = (text) => said.push(text);

const library = await instantiate();
for (const [what, value, given] of [
    ["number", 1.5, "1.5"], ["maybe", undefined, "-1.0"], ["maybe", null, "-1.0"], ["bigint", -(2n ** 63n), "-9223372036854775808"],
    ["boolean", true, "true"], ["text", "é\0", "é\0"], ["texts", ["a", ""], "a,"], ["bytes", new Uint8Array(9).subarray(2), "7"],
    ["numbers", [1, 2], "2"], ["object", new Proxy({}, {}), "2 objects"], ["object", () => 1, "2 objects"],
]) {
    js.during(() => value);
    assert.equal(library.ask(what), given);
}

// A result of another type ends the program, and says where.
for (const [what, value, says] of [
    ["number", "1", "gave a value of the type string, and its JSDoc says `number`"],
    ["number", null, "gave null, and its JSDoc says `number`"],
    ["number", 1n, "gave a value of the type bigint, and its JSDoc says `number`"],
    ["bigint", 2n ** 63n, "gave a value of the type bigint, and its JSDoc says `bigint`, which has 64 bits in Kova"],
    ["boolean", 1, "gave a value of the type number, and its JSDoc says `boolean`"],
    ["text", undefined, "gave undefined, and its JSDoc says `string`"],
    ["texts", ["a", 1], "gave a value of the type number, and its JSDoc says `string`"],
    ["texts", "a", "gave a value of the type string, and its JSDoc says `string[]`"],
    ["bytes", new Int8Array(1), "gave a value of the type object, and its JSDoc says `Uint8Array`"],
    ["numbers", [1, "2"], "gave a value of the type string, and its JSDoc says `number`"],
    ["object", null, "gave null, and its JSDoc says an object"],
    ["object", Promise.resolve(), "gave a promise, and its JSDoc says an object"],
    ["texts", ["a", , "b"], "gave undefined, and its JSDoc says `string`"],
    ["bytes", (() => { const a = new Uint8Array(8); structuredClone(a, { transfer: [a.buffer] }); return a; })(),
        "gave a value of the type object, and its JSDoc says `Uint8Array`, whose memory is still there"],
    ["object", 5, "gave a value of the type number, and its JSDoc says an object"],
]) {
    const one = await instantiate();
    js.during(() => value);
    assert.throws(() => one.ask(what), { name: "Panic", message: new RegExp(`\`js::${what}\` ${RegExp.escape?.(says) ?? says.replace(/[[\]]/g, "\\$&")}`) });
    assert.throws(() => one.ask(what), /has panicked/);
}
if (process.argv[3] === "dev") assert.match(said.at(-1), /js\.js:22.*\n.*library\.kova:18/s);

// A throw that nobody declared is a panic, and one that `@throws` says is an error.
{
    const one = await instantiate();
    js.during(() => { throw new TypeError("no such thing"); });
    assert.throws(() => one.may_fail(), { name: "Error", message: "TypeError: no such thing" });
    assert.throws(() => one.ask("number"), { name: "Panic", message: /`js::number` threw TypeError: no such thing/ });
}

// Whatever is thrown has a text, and a panic keeps it as its cause.
for (const [thrown, says] of [
    ["text", "Error: text"], [undefined, "Error: undefined"], [Symbol("s"), "Error: Symbol(s)"], [{ name: Symbol("n"), message: 1n }, "Symbol(n): 1"],
    [Object.create(null), "Error: a value without a text was thrown"],
    [{ get message() { throw 1; } }, "Error: a value without a text was thrown"],
]) {
    js.during(() => { throw thrown; });
    assert.equal(library.told(), says);
    const one = await instantiate();
    assert.throws(() => one.ask("number"), (error) => error.name === "Panic" && error.message.includes(says) && error.cause === thrown);
}

// An array is what the browser says, not what its properties say.
{
    class Liar extends Uint8Array { get length() { return 3; } get byteLength() { return 1 << 20; } }
    js.during(() => new Liar(8));
    assert.equal(library.ask("bytes"), "3");
}

// JavaScript doesn't call the module while that waits for it, but may call another.
{
    const one = await instantiate(), other = await instantiate();
    js.during(() => one.echo(new Uint8Array(1)).length);
    assert.throws(() => one.may_fail(), /the library runs just now/);
    let depth = 0;
    js.during(() => depth++ ? "deep" : other.ask("text"));
    assert.equal(one.ask("text"), "deep");
}

// What Kova drops, JavaScript may collect.
{
    const holder = library.holder(1000);
    assert.equal(await js.alive(), 1000);
    holder.free();
    assert.equal(await js.alive(), 0);
}

// The memory grows for the copy.
const large = crypto.getRandomValues(new Uint8Array(65536));
const many = new Uint8Array(40 << 20);
many.set(large, 30 << 20);
assert.deepEqual(library.echo(many).subarray(30 << 20, (30 << 20) + 65536), large);
