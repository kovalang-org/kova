// A method can be a reserved word, and classes can have the names of the runtime's own classes.
import { instantiate, WrongResult, Tasks, Instance, Object as Row } from "./app.js";

const lib = await instantiate();
const row = lib.default(4, 5, 6);
if (!(row instanceof Row) || lib.name(row) !== 456 || lib.name_(row) !== 6) throw new Error("wrong method");
row.free();
try {
    lib.words(null, 2, 0, 3, 4);
    throw new Error("accepted null");
} catch (error) {
    if (!(error instanceof TypeError && error.message.includes("`await`"))) throw error;
}
const first = lib.delete(lib.plus(39));
const second = lib.arguments(first);
const third = lib.promise(second);
if (!(first instanceof WrongResult && second instanceof Tasks && third instanceof Instance)) {
    throw new Error("wrong class");
}
if (await lib.await(third, 5, 6, { signal: new AbortController().signal }) !== 53) throw new Error("wrong result");
if (lib.words(1, 2, 0, 3, 4) !== 127) throw new Error("wrong arguments");
for (const object of [first, second, third]) object.free();
