# Encoding: values to and from data formats

Part of the [design brief](README.md). Related: [Generics](generics.md) (interfaces, function values), [Errors](errors.md) (`try` never wraps), [Strings](strings.md) (a `String` may hold invalid UTF-8), [Memory](memory.md) (`own`), [HTTP](http.md) (a JSON body, a compressed one), [Modules](modules.md) (no code generation at build time), [Security](security.md#cryptography) (digests against deliberate changes).

## The design in one example

```kova
struct Order implements serde::Serialize, serde::Deserialize {
    id: u64 #key("id"),
    customer_name: String #key("customerName"),
    note: ?String = null #key("note", omit_null),       // may be absent; a null left out
    coupon: ?String = null #key("coupon"),               // may be absent; a null written
    status: Status = Status.Open #key("status"),         // may be absent; always written
    payment: Payment #key("payment"),
}

enum Status { Open #value("open"), Closed #value("closed") }      // the variant's value alone

#key("type")                                                       // {"type": "card", "last4": "4242"}
enum Payment { Card #value("card") { last4: String #key("last4") }, Invoice #value("invoice") }

let text = try json::serialize(order)
let order = try json::deserialize<Order>(own text)
```

- **A type writes itself to a `serde::Serializer` and reads itself from a `serde::Deserializer`; a format implements those two for its syntax alone** (tokens, escapes, widths). Every schema rule is the type side's, written once in `std::serde`, so a format is a library a third party could write, JSON included.
- **Every field's key is named on its line and always written; there is no `#skip`.** A response is its own struct, so a secret isn't left out by a mark someone forgot.
- **Presence follows the struct literal's rule:** a field with a default may be absent, one without is required, and a `?T` accepts null (`retries: ?u32 = 3`: absent → 3, null → null). Every field is written, a null as `null`, except `omit_null` on a `?T = null`, which leaves a null out. A `serde::Presence` field's key may always be absent, read as `Absent`, and an `Absent` is left out.
- **Unknown keys are ignored by default and refused by `deserialize_strict`.** An ignored key is skipped, its syntax checked. A key the type knows, read twice, is refused in either mode; an ignored one repeated is accepted.
- **Enums: `#key` makes a key, `#value` a value.** An enum without fields is its variant's value (`"open"`); an enum with fields is an object, its `#key` (the tag) beside the variant's fields. Every variant needs a `#value`. Other shapes (a wrapping key, untagged) are a struct of optional fields; fields shared by variants are repeated in each.
- **`List<u8>` is bytes** (base64 in JSON); numbers such as `[255, 0]` are a `List<u16>`. So `u8` implements none of the walk's interfaces: `json::serialize(xs)` of a `List<u8>`, `Set<u8>`, `?u8` or `Map<String, u8>` is refused at compile time ("`u8` is bytes"). As a struct's field the compiler writes them by shape: `u8` a number, `List<u8>` bytes, `Map<String, u8>` a map of numbers. Hand-written code writes one `u8` with `s->write_uint(u64(v))` and reads it with `serde::read_u8(mut d)`.

## Marks, and the functions the compiler writes

**A struct or enum that names `serde::Serialize` or `serde::Deserialize` and declares no function of it gets one from the compiler**, as it gets `==`, hash, `clone` and `format` ([Generics](generics.md)). The marks say everything the wire needs; the compiler writes ordinary Kova from them.

- **Marks follow what they name:** `#key("…")` or `#key("…", omit_null)` after a field's type or default; `#value("…")` after a variant's name; `#key("…")` on the line above an enum with fields, naming its tag. The text is a plain literal, as written on the wire (no `${…}`).
- **Every declaration is checked, whether or not anything calls it**, each error at the mark or member, with a fix: a field without `#key` or a variant without `#value` (`missing-key`, `missing-value`); an enum with fields and no tag key (`missing-key`), one without fields with one (`wire-mark`); a key two fields share, a variant's field keyed as the tag, a value two variants share (`duplicate-key`, `duplicate-value`); `omit_null` anywhere but on a `?T = null` (`omit-null`); a `serde::Presence` whose default isn't `Absent` (`presence-default`); more keys than `serde::next_field` reads, 64 for a struct and 63 for a variant's fields beside its tag (`not-built`).
- **A field's type must have a form on the wire** (`wire-type`): a number, `bool`, `String`, `List<u8>` (bytes), one `?`, `List<T>`, `Map<String, T>`, `serde::Presence<T>` as a field's whole type, a struct or enum that implements the interface, a type parameter bounded by it; inside another generic type (`Set<String>`, `Page<?u32>`), a type that implements it. `??T`, `serde::Presence<?T>`, a map with other keys, an array and a function have none. A type of another module (`std`'s, a dependency's) without the interface goes in a struct of the program's, its functions by hand.
- **A hand-written function wins, per interface**: a type that declares `serialize` gets none written. **A mark nothing reads is an error**: on a type that writes each function it names (`manual-mark`), or on a type that names neither interface (`unread-mark`), so a forgotten `implements` is caught at the type.
- **The marks are the compiler's.** An unknown mark is `unknown-mark`, and another language's form (`#rename`, `#serde(…)`, `#[serde(…)]`, `#skip`, `#default`, `#flatten`, `#tag`, `omit_default`, `with:`) is named in the error. `#library::name` is kept free for marks a library may declare later.
- **The functions are written during compilation, never into the repo.** The signature is known in the declaration pass, so callers are checked against it; the body is written the first time a build reaches it, as ordinary Kova in its type's file (its imports, its module, private fields), and checked by the ordinary checker. A field written with a type alias needs no extra import for the alias's target: the compiler resolves it where the alias is declared. `kova doc --src Order.serialize` shows the written body. A type whose marks or field types have an error gets no body.
- **An error in written code is the compiler's bug** (`written-bug`): shown once, at the type, naming the function and the line it wrote; the way around it is a hand-written function.
- **The writer calls the field's own `serialize` directly** after `s->field("qty")`, so it needn't pass each value through an interface ([the shape](#the-shape-of-a-types-two-functions)). It uses `serde::write_field` when the receiver may be null or the method is private to another module. The reader calls `serde::read_field<T>(mut d, "qty")`. A `u8`, bytes and a map are read in place by a helper and written by their shape. When a helper takes a typed scalar reader, the compiler passes `T.deserialize`.

## The walk: `std::serde`

**Two interfaces on the type side, `deserialize` a function on the type:**

```kova
fn (v: Self).serialize(s: mut serde::Serializer) !serde::SerializeError      // serde::Serialize
fn Self.deserialize(d: mut serde::Deserializer) Self!serde::DeserializeError     // serde::Deserialize
```

A format's entry point names the type, `json::deserialize<Order>(own text)`, and calls `T.deserialize`. **`T.deserialize` is also the one typed scalar reader**: call `u32.deserialize(mut d)` or pass `u32.deserialize` as a callback. As with Go's `UnmarshalJSON`, a type has one hook for its wire form. The format interface still has separate operations such as `read_uint` and `read_text`; the type's hook selects the operation and enforces its range (`IntegerRange` for an out-of-range narrow integer).

- **A generic type implements them for the instances whose items do**, by a condition on its line ([Generics](generics.md#interfaces-and-generics)): `List<T>` and `Set<T>` (`serde::Serialize if T: serde::Serialize`), and a program's `struct Page<T> implements serde::Deserialize if T: serde::Deserialize`. So `json::deserialize<List<Page<Order>>>(own text)` reads any nesting of them.
- **The language's own types implement them by their lines in `std`**: `String`, every number type but `u8`, `bool`, and `?T` where `T` does, so `json::deserialize<u64>("7")` and `json::serialize(maybe)` of a `?Order` need no type around them. Every built-in type must have its line (`builtin-line`), so a deleted line can't drop a type's functions unseen.
- **`u128`, `i128`, `u256` and `i256` write decimal text at every magnitude.** JSON readers that use `f64` can lose digits past 2^53. Always quoting the digits keeps the wire type stable even for small values. The reader accepts text or an integer, using `read_number_text` for the latter so it needn't fit in 64 bits. It calls `T.parse`: bad syntax is `ExpectedInteger`, a value outside `T` is `IntegerRange`. Hex needs an explicit conversion.
- **An integer literal has no type to write** (`untyped-literal`, fix `json::serialize(u32(7))`), as for `std::Format`; a float literal is an `f64`.
- **`Map<K, V>` implements them where `K` is a `serde::MapKey`** (`fn (k: Self).write_key(s)`, `fn Self.read_key(text: String)`): an object's key is text, `String` the one built-in key; integer keys wait. `serde::Presence<T>` (a field's own) and arrays implement neither.

**A format implements two interfaces of primitive steps:**

| `serde::Serializer` | |
|---|---|
| `write_null`, `write_bool`, `write_int(i64)`, `write_uint(u64)`, `write_f32`, `write_f64`, `write_text(String)`, `write_bytes([]u8)` | one value each |
| `write_number_text(text)` | a number given as text, one finite decimal; anything else `NumberRange` |
| `begin_struct(fields)`, `field(key)`, `end_struct()` | `fields` the exact count written, a left-out field not counted |
| `begin_list(items)`, `end_list()`, `begin_map(entries)`, `end_map()` | exact counts |

| `serde::Deserializer` | |
|---|---|
| `options()` | `serde::DeserializeOptions.new(unknown, max_depth)`, made by the format's entry point |
| `offset()` | the input's byte where the last value, key, item or container end the reader reached began |
| `read_null` … `read_bytes`, `read_number_text()` | a value of another kind is an error, never a null or an end; number text as spelled, or decimal digits for a binary number (a float's shortest decimal) |
| `begin_struct()`, `begin_list()`, `begin_map()` | count depth: past `max_depth`, `Fault.Depth` |
| `next_key_in(keys)` | in a struct: the next key looked up in the type's key table, `serde::Key{ index, unknown }`; null at the end. Where unknown keys are ignored, a format may pass over their members itself, as JSON and CSV do, and make no `String` for a key without escapes |
| `next_key()`, `next_item()` | a map's keys, owned; a list's items |
| `peek()` | the next value's `serde::Kind`, nothing read |
| `skip()`, `look_tag(name)` | pass over a value; find a struct's tag ahead of the cursor; both count depth |

- **One routine reads a struct's keys: `serde::next_field(mut d, keys, mut seen, required)`** returns the index of the next key present, null at the end. It refuses a known key twice (`Duplicate`), skips or refuses an unknown one (`d->options().unknown`), and at the end names the first required key missing (`Missing`). `seen` and `required` hold a bit a key, so a struct has at most 64 keys. The format matches keys in place: no `String` is made for a known key without escapes.
- **Its helpers** read a field by its type's own `deserialize` (`read_field<T>`) or by a function given (`field`, `list`, `map`, `optional`), each putting its error under the key; `tag` finds an enum's tag wherever it is; `take` a required slot; `presence` a `serde::Presence`; `read_u8` reads a single byte as a number and `read_bytes` reads a `List<u8>` using the format's bytes operation. Neither uses the generic walk. A text key `map` reads twice is `Duplicate`.
- **Writers take no function; readers can.** `write_field(mut s, key, v)` writes the key and any `serde::Serialize` by its own `serialize`, and `write_presence(mut s, key, v)` writes no key for `Absent`. An alternate output walks the container itself or uses a wrapper type with its own `serialize`. A reader given a function stays useful: `serde::list(mut d, read_id)` can accept legacy spellings an item's own reader doesn't.
- **An optional of an optional has no form on the wire**: a null is one null, so the inner optional's null would read back as the outer's, and a `serde::Presence<?T>` holding null as its `Null`. The rule holds wherever the type is known: a field's type (`wire-type`); a type a call names, since `?T`'s lines hold only for a `T` that isn't optional itself (`json::serialize(x)` of a `??Order` and `json::deserialize<Map<String, ??u32>>` are `type-mismatch` or `unmet-constraint`); and an instance that gives a type parameter an optional (`Page<?String>`'s `next: ?T`, `save<T>(x: ?T)` given a `?String`), which `std`'s optional writers and readers check. Such an instance's error is shown once, at the call in code that isn't generic that makes it, or at the field holding the instance where that call is written code; `omit_null` doesn't escape it. As any error an instance gives, one in a function no test reaches is a warning until `--release`. The fix: a struct holding the inner optional as a field, an enum with a variant a state, or `serde::Presence<T>` for a key that may be absent, null or a value.
- **Read depth is the reader's**: `begin_*` count and refuse, and `skip` and `look_tag` count what they pass over, so a hand-written type between written ones can't restart the count. `DeserializeOptions.new` clamps `max_depth` to 64, which bounds recursive `skip` and reads of a `json::Value` on the stack; a format may ask for less. JSON and MessagePack read 64 nested containers and refuse the 65th (`Depth`). A format's own reader enforces the limit; the options don't count for it.
- **Write depth is the writer's**: `begin_*` refuses the 65th open container (`SerializeError.Depth`), in JSON and MessagePack, so a format doesn't write what it refuses to read. An optional adds no level; a struct, list or map adds one. This bounds the walk, not recursion in a type's own code before it calls the writer.
- **A wrong count panics**: JSON checks the counts given to `begin_*` as MessagePack needs them, counting values (a nested container is one), so a hand-written `serialize` with a wrong count fails in a JSON test before it corrupts a counted format. The count is a contract of the type's code, not invalid input.
- **Errors.** A reader's `serde::DeserializeError` holds `fault`, `path`, `offset: ?usize` and `message` (`Fault.Invalid`'s). The path is relative to the value being read (`lines[2].qty`, `stock["a.b"]`, empty at the root). A format's whole-document entry point returns `serde::DocumentError`, with the same fields and an `offset: usize` always set, as Go's `json.SyntaxError.Offset`: `lines[2].qty: integer out of range (byte 57)`. The type side adds the path as a failure passes out; a format adds a key only for a fault in an unknown member it passes over itself. `serde::SerializeError` is `NumberRange` (NaN, an infinity), `InvalidText` (a `String` that isn't UTF-8, [Strings](strings.md)), `UnsupportedValue` (a value the format has no form for, as a null in TOML) or `Depth`.
- **Every error names a byte, set in one place.** A format sets the byte of each fault it finds itself (syntax, a value of another kind, a number past `i64`/`u64`, `Depth`, `TrailingData`). The type side's faults carry none: the entry point passes every error through `serde::locate(mut d, e)`, which keeps a byte already set or uses `d->offset()`. Nothing is read between a fault and the entry point, so that is the byte of what was refused: a missing key names the struct's end, a repeated or unknown key its start, an unknown tag the tag's value, a value the type refuses the start of the last value it reached. A binary format names the byte where its encoding of the same thing starts.
- **A type with its own codec** writes the two functions itself, calling the same functions: `Email.deserialize` reads `String.deserialize(mut d)`, builds through `Email.new`, and refuses with `serde::invalid("not an email address")` (`to: not an email address`). A hand-written struct reads its keys with `next_field` too.
- **A document embedded as text is read with `serde::read_embedded(mut d, json::deserialize<T>)`.** A fault decoding it is `Invalid` at the outer text value, the inner fault its message: `payload: embedded document: qty: expected an integer (byte 8) (byte 12)`. The path and final byte are the outer input's, which an inner byte can't be mapped into exactly after unescaping or from a binary format. `try json::deserialize<T>(own text)` inside a reader is `try-wrap` ([Errors](errors.md): `try` never converts), so a separate document's error can't pass up as a fault of the outer one. An embedded decode has its own reader and depth limit.
- **`serde::Kind` and `serde::Fault` grow**: code tests `d->peek() == serde::Kind.Null`, never a whole `match`.
- **No I/O**: a value is read from and written to memory whole.

## The shape of a type's two functions

Both are the compiler's from the marks; a type that writes its own calls the same functions. Every rule is `std::serde`'s; the type's code names keys and types. For `struct Line { sku: String #key("sku"), qty: u32 = 1 #key("qty"), tags: List<String> #key("tags") }`:

```kova
fn Line.deserialize(d: mut serde::Deserializer) Line!serde::DeserializeError {
    try d->begin_struct()
    var seen: u64 = 0
    var slot_0: ?String = null
    var slot_1: ?u32 = null
    var slot_2: ?List<String> = null
    for let index = try serde::next_field(mut d, ["sku", "qty", "tags"], mut seen, 0b101) {
        match index {
            0 =>
                slot_0 = try serde::read_field<String>(mut d, "sku")
            1 =>
                slot_1 = try serde::read_field<u32>(mut d, "qty")
            2 =>
                slot_2 = try serde::read_field<List<String>>(mut d, "tags")
            _ =>
                panic("next_field returned an index past the keys")
        }
    }
    var value = Line{ sku: serde::take(own slot_0), tags: serde::take(own slot_2), .. }
    if slot_1 != null {
        value.qty = slot_1
    }
    return value
}

fn (v: Line).serialize(s: mut serde::Serializer) !serde::SerializeError {
    try s->begin_struct(3)
    try s->field("sku")
    try v.sku.serialize(mut s)
    try s->field("qty")
    try v.qty.serialize(mut s)
    try s->field("tags")
    try v.tags.serialize(mut s)
    try s->end_struct()
}
```

- A field with a default is given by the literal's `..` and set after it where its key was read; a `?T = null` and a `serde::Presence` are their slots.
- `omit_null`: the count is `9 + usize(v.note != null)` and the field written under `if v.note != null`.
- An enum with fields reads its tag first, `serde::tag(mut d, "type")`, so a late tag is found, then a `match` on it, an arm a variant; a value no variant has is `UnknownTag`.
- In an earlier compiler that emitted C and used `write_field` for every serializable field, measured on a 300-type project with every type reached: a type's two functions cost `kova check` 0.34 ms and 0.21 MiB, and 703 lines of development C. A batch of 20,000 records written and read back 20 times (`--release`) takes 1.36 s, against 1.39 s with two calls a field (the key, then the value).

## `std::json`

| | |
|---|---|
| `json::serialize(v: serde::Serialize) String!serde::SerializeError` | compact |
| `json::serialize_indented(v, indent: u32)` | a member or item a line, `indent` spaces a level; 0 panics |
| `json::deserialize<T: serde::Deserialize>(text: own String) T!serde::DocumentError` | unknown keys ignored |
| `json::deserialize_strict<T: serde::Deserialize>(text: own String) T!serde::DocumentError` | an unknown key is `UnknownKey` at its path |

- **No entry point takes a reader.** A versioned reader or a test's probe is a struct around the value whose `deserialize` calls it: `struct OrderV1 implements serde::Deserialize { order: Order }`, `json::deserialize<OrderV1>(own text)`. Why: one form per job, and what most programs read is a type's own; Go's `json.Unmarshal` has one form too, a custom one through `UnmarshalJSON` on a wrapper type.
- **A different job, a different name: no options struct** (none of its knobs varies between programs). Fixed: depth 64, key order (declaration; a map's insertion), known keys read twice refused, data after the value refused (`TrailingData`), no HTML escaping.
- **Input is an `own String`**, what `read_all` gives; a literal passes bare; a caller that keeps the text clones it. The value is returned, never filled in: nothing half-built or stale on failure.
- **An HTTP handler calls neither**: `try req->read_json<T>(limit, io)` reads a body, `http::Response.json(status, value)` writes one ([HTTP](http.md#json-bodies)). A `String` given to `Response.json` or `http::ClientRequest.json` is written as one JSON string, as any `serde::Serialize`; JSON text made elsewhere goes as it is through `bytes`, as both functions' docs say. A `T` of a generic body is written as what it is.
- **A program's own error type wraps a `serde::DocumentError` in four lines** ([Errors](errors.md): `try` never converts).
- **JSON's choices**, which another format needn't copy: an integer is the integer production (`2.0` and `2e0` are `ExpectedInteger`); `-0` reads as `0`; a float read accepts an integer; `read_f32` rounds once from the text; an out-of-range integer is `IntegerRange`, an out-of-range float `NumberRange`; text is valid UTF-8, `\u` escapes decoded, a lone surrogate `BadSurrogate`; writing escapes only `"`, `\` and control characters; floats the shortest decimal that reads back (`12.5`, `1e21`); bytes padded RFC 4648 base64; number text kept as spelled (`12345678901234567890.123456789`).
- A late tag costs a rescan of the members before it.

## `json::Value` and the wire test

**`json::Value` is a document of any shape, for a type's free-form parts** (`metadata`, a webhook's `data`): Go's `any`, Rust's `serde_json::Value`.

```kova
pub enum Value implements serde::Serialize, serde::Deserialize, std::Equality, std::Format {
    Null,
    Bool { value: bool },
    Number { text: String },                // as the input spells it
    Text { value: String },
    List { items: indirect List<Value> },
    Object { members: indirect Map<String, Value> }, // in the order read or put
}

struct Event implements serde::Serialize, serde::Deserialize {
    id: String #key("id"),
    data: json::Value #key("data"),                       // any document under "data"
    metadata: Map<String, json::Value> #key("metadata"),
}
let plan: ?json::Value = event.metadata.get("plan")       // then plan.text(), …
```

- **It is a wire type itself**, its two functions `std`'s own: a field, a `List<json::Value>`, a `Map<String, json::Value>`, a `?json::Value` need no line of the program's, and `json::deserialize<json::Value>(own text)` reads any document. It reads what `d->peek()` says comes next, so any format on the walk reads one; a kind with no JSON form (MessagePack's `bin`) is `Fault.Invalid`.
- **A number keeps its text**: `12345678901234567890.1`, `1e400`, `-0` and `0.10` are written back as read. Two numbers are equal when their texts are: `1.0` isn't `1`, as with serde_json's `arbitrary_precision`. `v.number()` gives the text for `i64.parse` or a decimal type. A number from MessagePack is its integer's digits or its float's shortest decimal, which keeps the decimal text, not the float's width.
- **Only the container variants box their payload** (`indirect`, [Memory](memory.md)), so a slot stays small; a `match` still reads the list or map in place. Their literals own their payload, even passed to a read-only call: `show(json::Value.Object{ members: own members })`.
- **An object keeps its members in order** (a `Map`'s insertion order, the same at every hash seed, [Control flow](control-flow.md)); two objects are equal with the same members in any order, as two `Map`s are. A key read twice, after its escapes, is `Duplicate`. The reader's depth limit holds: 64 containers read, the 65th `Depth`.
- **Text is valid UTF-8 when read** ([Strings](strings.md)); a `Value` a program builds may hold any `String`, and one that isn't UTF-8, or a number text that isn't one finite decimal, is refused when written (`InvalidText`, `NumberRange`).
- **Few accessors, each null for any other kind**, after serde_json's `get` and `as_str`: `v.get(key)` and `v.item(i)`, each a `?Value` view into `v`; `v.text()` and `v.number()`, `?String` views; `v.boolean()` (`bool` names a type); `v.is_null()`. A list's items or an object's members whole are a `match` on the variant. No chaining: each `?Value` is tested ([Errors](errors.md): no `?.`).
- **Its text is its compact JSON**, in `${v}` and a failed `expect` of a comparison. One the writer refuses, too deep or not UTF-8, shows a marker saying why in its place, never partial JSON or a panic.
- **A `?json::Value` reads `null` as the optional's null**, never `Value.Null`; a `Value` field that may be null holds `Value.Null` instead.

**`testing::expect_wire(value, text)` pins a type's wire form** ([Tooling](tooling.md), Tests): the value writes exactly `text` as compact JSON, compared byte for byte, and `text` reads back to a value equal to it. The type comes from the value, so a test names neither a reader nor a type. A failure says which half failed and shows what it found; for other text, both texts around the first byte where they part, with a caret. It needs both interfaces and `==` (`unmet-constraint`); a type only written, as a response, is pinned with `testing::expect(try json::serialize(reply) == text)`.

## MessagePack, the second format

**MessagePack is a library outside `std`, written on the walk to test it** (`tests/cases/encoding/serde_json_msgpack`): `msgpack::serialize`, `deserialize` and `deserialize_strict` take and give a `List<u8>`, JSON's entry points' shape. The shared fixture types, the shared format tests and `serde::Presence` run on it unchanged; shared schema refusals give the same fault at the same path. What it showed:

- **Counts up front are enough:** `begin_*` write the header; nothing is patched later. JSON has no count in its syntax but checks the same contract.
- **Definite lengths** make depth the open frames, the same 64 as JSON's; `look_tag` scans a byte position, no copy.
- **Keys are matched in place**, the key's bytes against the type's keys; a `String` for an unknown key alone.
- **`offset()` is the last thing reached, not the cursor**: a struct's end is the byte after its last value.
- **Bytes of another kind are `ExpectedBytes`** where a format's bytes are a kind of their own; JSON gives `ExpectedText` for a value that isn't text and `InvalidBytes` for malformed base64.
- **No `serde::Kind` for an extension** (MessagePack's own types, as its timestamp): read or peeked at, `Syntax`; `skip` passes over it. A format type the walk lacks waits for `Kind` to grow.

Its choices, which another format needn't copy: a struct and a map are both a map with text keys; bytes are `bin`, a `str` isn't bytes; an integer in the fewest bytes, read at any width in range; `f32` and `f64` each at its width, an `f64` never narrowed (as Go's and Python's writers); `write_number_text` takes an integer in `i64`/`u64` range or the shortest decimal of a finite `f64`, which it writes as an `f64`; other spellings (`12.50`, `1e3`) are `NumberRange`.

## `std::csv`

- A `csv::Reader<R>` owns a `std::Reader`. `read_row(io)` returns `?Row!ReadError in r`, null at end. The row and `field(i)` borrow until the next read. `read_header(io)` takes the first row as an owned `Header`; `names()` gives its names in file order and `column(name)` requires exactly one match. No implicit header, trimming or guessing the separator.
- A single byte separates cells. Quoting is by `"`, doubled inside. Quoted line endings are data. A quote after text (`5" pipe`) is literal, but after spaces alone it is an error: likely an attempt to quote. Text after a closing quote is an error. LF and CRLF end rows; a final line end is optional. Skip blank lines and one initial UTF-8 mark. Refuse a UTF-16 mark. Limit each row to 16 MiB including 24 bytes a cell, so neither an open quote nor a run of separators can exhaust memory.
- The first row sets the width so an index found once stays valid. `accept_uneven_rows()` pads with empty cells and drops only empty extras. It can hide a truncated row. `Width` consumes the row, and a timeout or cancellation retains a partial row for retry. Syntax, size and permanent stream failures stick: no one knows whether the next LF ends a row. `ReadError` names a physical line and byte from one, including embedded LFs.
- `row.read<T>(header)` walks a flat `serde::Deserialize` struct by exact keys. Only requested names need be unique. A missing column takes a default if present, even on a mistaken rename; check names explicitly for that or a header with no data. Empty means null for an optional, empty text for `String` and an error for a number or boolean. Struct text is UTF-8, unlike a raw field. Float fields use `f32.parse` or `f64.parse`. Conversion errors do not affect the next read.
- A `csv::Writer<W>` buffers to a `std::Writer` and must end by `finish(io)` or `discard()`. `write_row` takes a row of bytes. To filter or merge without copying cells into a list, pass each borrowed field to `write_cell(cell, io)` and call `end_row(io)`. The writer keeps the row in memory until then. A stop before either call accepts nothing; retry that call. A stream failure sticks. Mid-row, `write_row`, `write` and `finish` panic; `discard` drops the unfinished row. Both ways of writing the first row set the width and supply the names for `write`, which places a `serde::Serialize` struct by key. Explicit names make an empty export possible without reflection and prevent a silent column swap. Zero cells, a change of width or a key with no unique column panics. Null and empty text cannot be distinguished. Quote separators, quotes, CR, LF, a sole empty cell and a first cell starting with a UTF-8 mark. End with LF for line tools. Quoting cannot prevent spreadsheet formula execution; do not alter the data, including negative numbers.

## Formats in three tiers

1. The walk alone: JSON in `std`; MessagePack, TOML, YAML, CBOR, rows by column name: libraries.
2. A format that needs the fields before a value (columnar files, an automatically derived CSV header): the walk and one more function a type, `T.describe()`, when the first such format is wanted.
3. A format whose contract is its own schema file (Protobuf): a tool outside `kova` that writes Kova, checked in or produced outside the build ([Modules](modules.md)).

## Stability

**The walk is experimental: its interfaces may change while the formats on it are only ours.** It is stable once integer map keys are in, a compatible way to add functions to the two interfaces exists (default bodies with a sound "unsupported", or extended interfaces), and an independent third format is written on it (MessagePack was written beside the walk).

## `std::checksum`

- **`std::checksum` catches accidental corruption, not deliberate changes.** `checksum::adler32` is zlib's checksum, in Kova on [SIMD vectors](expressions.md#simd-vectors), 16 bytes at a time. Prefer CRC-32C for new formats. `checksum::crc32` (IEEE: gzip, PNG, zip) and `checksum::crc32c` (Castagnoli: iSCSI, ext4) run in Kova on the CPU's CRC instructions where it has them (x86-64's SSE4.2 and PCLMULQDQ, ARMv8's CRC32), tested once per buffer unless the target guarantees them, and by a table in Kova elsewhere: about 1 GB/s by table, 15–25 GB/s by instruction over 4 KiB records. `std::Hash` is for map keys, seeded per process, and is never a stable digest.

## `std::gzip`, `std::zlib` and `std::raw_deflate`

Compression in `std` is written in Kova, not wrapped C: a server needs it on its first day, and it shows what checked code reaches. The three formats around deflate are built, each a module with the same names. `std::zstd` has them too.

- **Whole data goes through a function, a stream through a `Reader` or a `Writer`.** `gzip::decompress(bytes, limit)` takes bytes read by their own source's `read_all`, so a request stays whole for its answer. `gzip::Reader<R>.new(stream, limit)` is a `std::Reader` like any other, for a file, a body or lines. It has no `read_all`: that would be a second way to decode whole data, and would bound only the decoded side.
- **The limit is on everything a `Reader` gives, set where it is made.** A few KB can decode to gigabytes. A loop that has to count is a loop that can forget to, and its small buffer makes it look safe in review. A stream that may be endless says `u64.MAX`, which a reviewer sees.
- **`decompress` fails with `std::DecompressError`, not `std::IoError`.** `try` in a handler would otherwise turn a client's bad upload into the server's own failure (500). A `Reader` is a stream, so it fails as streams do, with two kinds added: `Corrupt` and `Unsupported`.
- **After the data the input must end.** gzip's joined members are one stream, as `gunzip` has it; anything else is `Corrupt`, zeros included, as in Go, and in zlib and raw deflate so is a second stream. A `Reader` reads on to find out, which also lets an `http::Body` give its connection back. So a `Reader` is for a stream that ends with its data.
- **Raw deflate is `std::raw_deflate`, not `std::deflate`.** Zip files need it. But the coding that HTTP names `deflate` is zlib's format (RFC 9110 8.4.1.2), so `deflate::decompress` beside `content-encoding: deflate` would compile, look right and be wrong. Its docs say that it has no checksum, so that a caller looks for its container's.
- **zlib data that needs a preset dictionary is `Unsupported`.** PNG, HTTP, PDF and git have none, and an argument for it would stand in every call.
- **An empty input is `Truncated`**, not an empty result: a failed download looks like that.
- **`read` never waits while it holds decoded bytes**, so what a peer flushed arrives when it is sent, and the last bytes come before the look at what follows them. The checksum comes after the bytes, as in every streaming decoder, so only the final null says that they were right.
- **Every `read` looks at whether its `io` has stopped, and so does every 64 blocks or members without output.** A 4 KB file can decode to 128 MB from memory, and empty blocks give nothing that a limit could count.
- **A `Writer` must be ended**, by `finish` or `discard`, as a `std::BufferedWriter` is: it holds up to about 100 KB, and a stream without its end is cut short. Both give the stream back, so that a draft can be finished after `finish`, and a stream that must be ended isn't lost by `discard`. `flush` ends on a byte boundary where a reader has all that was written so far, and writes nothing if that is nothing new.
- **Every failure of a `Writer` sticks**, `Cancelled` and `TimedOut` included: part of the output may be lost, and what comes after a gap decodes to nothing.
- **A level has a name, not a number**: `std::CompressionLevel.Fast`, `.Balanced` and `.Small`, the same for every format. A number would promise a scale, and mean another thing in each format. A level is there only while it gives a trade of its own between size and time. `Small` is for data compressed once and kept or sent many times. It isn't called `Smallest`, as a far slower search would still find more: libzstd's level 19 leaves a tenth less than it for twelve times the time. HTTP answers stay at `Fast`.
- **The bytes written depend only on the input, the level, where `flush` was called and the version of Kova**: not on the CPU, the target or how the input was split into writes, so that something built on two machines comes out the same. Compared on x86-64 Linux and arm64 macOS: gzip and zstd of the [benchmark's inputs](../bench/compression/README.md#inputs) and of 3,000 pieces of them, at every level, whole and through a `Writer`. Another version may write others. gzip's header has no name and no time.
- **What doesn't compress hardly grows**: by five bytes in about 32 KiB, and the format's frame. Each block is written as it is, with the fixed codes or with its own, whichever is smallest.
- **At `Balanced` deflate finds matches in two ways, and changes between them by the data.** Where matches are long or rare it searches: its time goes with the matches, and it passes over what doesn't match. Where they are short and many it plans: one candidate a place, and then the cheapest way through each 512 bytes, from their end back, without a branch to guess wrong. That takes about the same time for each byte. The work of the parts before decides, never the time, so the bytes stay the same everywhere. The cost is a second table of 32 KiB, made only when something is planned, and code of its own. It buys an eighth of the time on the [benchmark's](../bench/compression/README.md#inputs) files, for slightly smaller output.
- **At `Small` deflate goes farther in both ways.** The search looks at up to 400 places instead of 24. The plan has several matches for each place, from a tree of the last 32 KiB sorted by what follows each place, so that few steps pass many of them, and goes through 4,128 bytes at a time. On the benchmark's Silesia files that leaves 30.95%, against `Balanced`'s 31.88%, for 4.3 times the time, and on its logs 9.64% against 10.06% for 2.9 times. A plan for all data was tried: logs then took ten times `Balanced`'s time, and one came out larger than there.
- **madler/zlib 1.3.1 is what `tools/gzip_fuzz` compares with**: the same accept or refuse, for the same reason, and the same bytes, those before a failure included. Some damage is named earlier than zlib names it: a wrong first byte, the first wrong byte of a checksum, a preset dictionary, and an empty code for the code lengths. zlib takes a match that reaches past the smaller window its header names, and so does `std`. On arm64 macOS a million inputs of reading and a million of writing showed no difference.
- **The decoder does no I/O and isn't generic.** It takes slices and says what stopped it, so it is compiled once, in `std`, and a program compiles only the shell around its own stream. The decoder of deflate and that shell are `std::codec`, which only `std` imports: a format is a small frame around the first, or a decoder of its own in the second. It writes into a buffer that holds its history too: the result itself, or 64 KiB of a stream whose later half moves down. A match is then a copy within one slice, and a `Reader` holds at most about 92 KiB: its two buffers begin at 4 KiB each and grow with the stream, beside 11 KiB of tables.

## `std::zstd`

Its names and all that is said of the others above hold for zstd (RFC 8878), but for what the format does differently.

- **A frame names its own window, and the caller doesn't.** A `Reader` refuses one over 128 MiB as `Unsupported`, as the `zstd` command does by default. A second bare number beside `limit` would be easy to swap with it. Memory follows what was decoded, never the header, so a small file that names a wide window costs nothing, and `limit` bounds it too. `decompress` takes any window: it holds the whole result anyway.
- **A match farther back than the frame's window is `Corrupt`**, as the RFC has it, and one of exactly the window is right. libzstd doesn't look, and gives wrong bytes for some such frames, depending on how its input was split.
- **What a frame claims to decode to is a promise.** More than is left of `limit` is `TooLarge` before anything is decoded; another number than comes out is `Corrupt`. It is never a reason to allocate: `decompress` reserves at most 32 times the input for it.
- **A frame that names a dictionary is `Unsupported`.** Skippable frames are skipped, and the formats before zstd 0.8 are `Corrupt`.
- **The checksum is optional in the format**, and checked where there is one.
- **libzstd 1.5.7 is what `tools/zstd_fuzz` compares with**, by its stream decoder without the old formats: the same accept or refuse, for the same reason, and the same bytes, those before a failure included. Where libzstd accepts what the RFC forbids, and its fast paths accept what its plain ones don't, the tool says so and expects a refusal. On arm64 macOS a million inputs of reading and a million of writing showed no difference.
- **A `Reader`'s buffer starts over from its front** instead of moving a window down, as moving 8 MiB costs more than it saves. The bytes a match may still need are then in two pieces, and one that begins in the older piece is copied by a path of its own. The buffer grows with the output to the window, one block and 96 bytes; beside it are one compressed block, one block's literals and 15 KiB of tables. While it grows its old and new copies are both there for a moment, and the smaller ones it had stay with the allocator: a program that reads a long file peaks at 4 to 9 MiB over a window of 1 to 128 MiB, 17 MiB for `zstd`'s widest usual one of 8.
- **What `std` writes is one frame**, with a checksum. `compress` says its size, and so does a `Writer` whose data ends within its first 128 KiB, which then writes the same bytes as `compress`: a reader can reserve what it needs. The window is 512 KiB at `Fast`, 2 MiB at `Balanced` and 4 MiB at `Small`, or the data where that is smaller, so every reader takes it: HTTP's (RFC 9659) allows 8 MiB. No block refers to a dictionary, and only `Small` ends one early for a better code.
- **`Fast` and `Balanced` are libzstd's levels 1 and 3**: one table of the last place of each hash, or two, of 8 bytes and of 5. The sizes come out about the same. An entry has some bits of the hash beside the place, so a wrong one costs no look at the data. The tables and lists follow the size of the data where it is known, as a body of 1 KiB can't afford to clear 768 KiB. The hash at `Fast` follows it too: of 5 bytes up to 16 KiB, of 6 up to 256 KiB, else of 7. On large data 7 are faster than 6 by about a tenth and leave 1.3% more bytes, so a repeat of 4 to 6 bytes is mostly found there only at the last distance; `Balanced` finds those of 5.
- **`Small` is near libzstd's level 9**: up to fifteen places a hash, each with a byte of the hash apart from it, so that one comparison of 16 bytes says which are worth a look; and a match is put off if one of the next two places has a better one. It leaves 11% fewer bytes than `Balanced` for 5 times the time, and takes 1.4 times libzstd's on x86-64 and 1.2 times on an M4. A `Writer` holds about 15 MiB once it knows that the data is long. A `flush` tells it so, even after 1 KiB, and then making the tables is nearly all of its time: a stream that is flushed often is better off at `Fast`.
- **Every encoder has the same shell.** `codec::Encoded` gathers, writes and ends, for any `codec::Encoder`: deflate's or zstd's. As for reading, only that shell is compiled into a program.

## Costs accepted

- `std` knows the walk: the routine's rules change with a `std` release; a library can't replace them.
- The compiler knows the marks: their rules and the shape of the code it writes change with a compiler release, and a library can't add to them.
- A table call a value (an interface's), against code written for one format: 1.03–1.16×.
- A struct of more than 64 keys isn't read by `next_field` (`seen` is a `u64`).
- A generic instance's `??T` is found where the instance is made, not where its type is written: the error is at `json::deserialize<Page<?String>>(…)`, and a `let` that names `Page<?String>` has none.
- A type's own code that writes a null itself, not through the checked functions, isn't checked: a hand-written `Crate<T>.serialize` that writes `null` for `b.v == null`, given `Crate<?u32>`, writes a present null as an absent one. A check on what a body writes is flow analysis.
- A reader that isn't a type's own `deserialize` is a wrapper type, about four lines a reader; a format's shared tests take its entry point once for each type read.
- `own text` at each call where the caller holds the text; a clone where it keeps it.
- A map's keys are text: `Map<u32, T>` waits for integer keys. A `Map` read through its line clones each key's text once, where a field's `serde::map` doesn't.
- A `u64` past 2^53 as a JSON number loses precision in JavaScript readers, as in Go and serde.
- A type's own refusal names the last thing it reached, not the start of its value: a whole struct refused after its read names its end.

## Alternatives considered

| Idea | Why not |
|---|---|
| Each type's generated code holding every rule, as Rust's serde derive | On 300 types, each type reached cost 929 lines of C, 7.0 ms at `-O0` and 11.7 KB of release binary, against 785, 6.5 ms and 7.0 KB with the rules in one routine |
| The format handing each key to the type as a `String` to compare | A `String` a key: 68–73% more allocator calls |
| An options struct at each call (`json::Options{ .. }`) | Seven tokens of "the usual" at nearly every call; none of its knobs varies between programs |
| A second entry point taking a reader, `json::deserialize_with(own text, read)` | Two ways to read a type, and the reader passed would most often be the type's own; a wrapper type does it, as in Go |
| Separate typed helpers for scalars implementing `serde::Deserialize` | They duplicate `T.deserialize` for the same type, even as callbacks; a custom reader remains useful when it accepts a different wire form |
| `omit_default`, Go's `omitempty`, serde's `skip_serializing_if` (a value equal to its default left out) | Needs `==` and a list of types; the default becomes part of the wire; can't leave out an empty list |
| `json::Value`'s number as an `f64` (Go's default `any`) | `12345678901234567890.1` and a 64-bit id past 2^53 change on their way through; the text costs a `String` a number |
| A bytes variant in `json::Value` | JSON has no bytes: a `Value` written as JSON couldn't be read back as itself |
| `u8` a number of the walk, `List<u8>` a list of numbers and bytes a type of their own (Rust's serde) | `data: List<u8>` as `[0,1,…]` is 3–4× the bytes, Go writes `[]byte` as base64, and a wire form can't be taken back once programs depend on it; the refusal is at compile time, and lifting it later only accepts more |

### Not yet

- `with:` on a field, a module's codec for a dependency's type (serde's `#[serde(with)]`): a wrapper type does it, as in Go; it would come if wrappers prove a burden in real programs.
- A `Value` read into a type afterwards (deferred decoding) and a `Value`'s raw text (Go's `RawMessage`): each is one more walk function per side, addable without changing what a program wrote; it waits for a program that asks.
- `T.describe()`, the fields before a value, for formats that need them: the first such format wanted.
- Integer map keys (`Map<u32, T>`): part of making the walk stable.

## Open questions

Each question's recommended option is what the language does.

### Question 310: a double optional field with `omit_null`

`v: ?T = null #key("v", omit_null)` in `Crate<?u32>` could write an absent key, a null and a value, three states; the reader takes a null as the outer null.
- **A: refuse it both ways** (recommended): `wire-type` at the call or the field holding the instance; `v: serde::Presence<u32> #key("v")` for three states.
  + one type names the three states  − an instance that could be written is refused
- **B: accept it and read the three states apart**: an absent key is the outer null; a present key fills the outer optional even when its value is null.
  + both formats could round-trip the three states  − a second spelling whose meaning depends on `T` and the mark
Why A: `Presence` says what the field means on its line. Go's `omitempty` on `**T` can also write three states, but its reader doesn't keep them. Confidence: high; a need to keep the stored type would favor B. Easiest to reverse: A (B accepts more).

### Question 311: float text written back to MessagePack

A `json::Value` read from MessagePack can hold `12.5` as number text. Writing it back shouldn't change its text.
- **A: accept the shortest `f64` decimal** (recommended): `12.5` writes as an `f64`; `12.50` is `NumberRange`.
  + a `Value` keeps its text  − an `f32` becomes an `f64` (five wire bytes to nine), and other decimal spellings are still refused
- **B: accept integer text only**: a float is written through `write_f64` on a typed value instead.
  + no float conversion for untyped numbers  − a `Value` can't write back a float it read
Why A: it matches the reader without changing the text, unlike decoding any number into Go's `float64`. Confidence: high; a need to keep a float's width would need more than number text. Easiest to reverse: B (A only accepts more).

### Question 312: writers taking a function or a value's own `serialize`

`v.items.serialize(mut s)` and `serde::write_list(mut s, v.items, Line.serialize)` write the same thing.
- **A: use the values' own functions** (recommended): no callback writers or scalar adapters; `write_presence` takes a `Presence<T>` where `T: serde::Serialize`; byte-shaped fields use the writer's primitives.
  + the value says how it is written  − an alternate item encoding needs an explicit loop or a wrapper
- **B: keep a list writer taking a function**, for a list with a local item encoding.
  + no explicit loop for alternate items  − ordinary lists get two forms
Why A: Go's `MarshalJSON` on a wrapper does local output; its common path has no second list writer. Every hand-written list call in the cases used the items' own encoding. Confidence: medium; repeated alternate writes would favor B. Easiest to reverse: A (a targeted helper later accepts more).

### Question 313: readers taking a function

`serde::list(mut d, read_id)` reads numbers and legacy strings into a `List<u64>`; the list's own reader accepts numbers alone.
- **A: keep the readers** (recommended): legacy readers and byte-shaped fields are composed in place.
  + indexed and keyed errors without a custom loop or a conversion pass  − an ordinary reader can be passed too
- **B: only `T.deserialize` and wrapper types**, as Go's `UnmarshalJSON` for special cases.
  + one form  − wrappers in the stored type, or another pass to unwrap them
Why A: the wire's alternatives need not appear in the program's types. Confidence: medium; an equally direct wrapper without conversion would change it. Easiest to reverse: A.

### Question 314: depth when writing

A program can build a `json::Value` much deeper than either reader accepts.
- **A: writers refuse the 65th open container** (recommended): `SerializeError.Depth`.
  + bounds the walk and matches both readers  − no encoding of documents meant to be deeper
- **B: no write limit**: the reader alone limits depth, as Go's JSON parser does for finite trees.
  + any depth in theory  − a deep value can overflow the stack and can't be read back here
Why A: a format shouldn't write documents it refuses on depth. Confidence: high; a format needing deeper trees with a bounded stack would change it. Easiest to reverse: A (raise the limit later).

### Question 315: JSON checks `begin_*` counts

Written code computes counts; a hand-written `s->begin_struct(n)` can still get `n` wrong.
- **A: panic on a mismatch** (recommended): one count left a frame.
  + a test catches a broken codec in JSON before it corrupts a counted format  − the checks run on written code too
- **B: ignore the count in JSON**, as Go's JSON output needs no length.
  + cheaper writes  − the bug stays silent until the type is written in a format like MessagePack
Why A: the same type code serves both formats. Confidence: high; a measured cost on the hot path would change it. Easiest to reverse: A (removing the check later accepts more).

### Question 316: formatting a too-deep `Value`

`${v}` can't return `SerializeError.Depth`.
- **A: a marker in place of the value** (recommended), showing the writer's error, as for invalid UTF-8: `<a json::Value that isn't JSON: a value nested more than 64 levels deep>`.
  + error reporting can print the value without panicking  − no prefix of the document
- **B: panic with the depth error**: never give the caller text that isn't JSON.
  + the marker can't be mistaken for wire JSON  − reporting an error can end the program
Why A: formatting is for display; `json::serialize` is the fallible wire API. Confidence: high; a caller needing a partial display would change it. Easiest to reverse: either.

### Question 317: one helper writes a field, its value any `serde::Serialize`

A hand-written `serialize` can write each field's key and value in one call; the question is that call's shape.
```kova
try serde::write_field(mut s, "id", v.id)        // A: any type that implements serde::Serialize
try serde::field_u64(mut s, "id", v.id)          // B: a helper a built-in type; a struct's field two calls
```
- **A: `serde::write_field(mut s, key, v)`, `v` any `serde::Serialize`** (recommended): a built-in type by its line, a list, an optional, another module's type, a type parameter; reading's twin is `serde::read_field<T>(mut d, key)`.
  + one name a direction, the key and the value on the line  − a table call a field, the value passed as an interface value
- **B: a helper a built-in type** (`field_u64`, `field_text`, … 13 a direction).
  + a direct call  − the type spelled in each name, said by the field already; a struct's or a list's field still two calls
Why A: Rust's serde writes a field the same way, `state.serialize_field("id", &self.id)`, any `T: Serialize`; Go's `encoding/json` needs no call. On the 300-type project, A cut development C from 754 to 703 lines a type; B can't be thinner for a struct's field and names 26 functions. Confidence: high; a measured cost of the table call on a large document would change it. Easiest to reverse: either; the written code and a few hand-written lines change, no program's wire.

### Question 318: an optional of an optional on the wire

A null is one null, so a `??T` holding a present null and an absent one write the same `null`; read back, the present null is lost. It comes up as a field `??T`, a generic type given an optional (`Page<?String>`'s `next: ?T`), a root, an item or a map's value. `serde::Presence<?T>` has the same hole.
```kova
let x: ??Order = inner                    // inner: ?Order = null
let text = try json::serialize(x)         // A: type-mismatch   B: "null", read back as null   C: "[null]"
```
- **A: refused wherever the walk takes one** (recommended): `wire-type` at a field or instance, `type-mismatch` or `unmet-constraint` where a call names it; the fix names a struct holding the inner optional, an enum, or `serde::Presence<T>`.
  + never silently wrong; one check for every format  − a generic instance's error is at the call that makes it
- **B: accepted, lossy**, as Go's `**T` and Rust's `Option<Option<T>>` (serde: `null` both ways).
  + nothing refused  − a value changes on the round trip, with no error
- **C: a form of its own for the inner layer**: a present inner value wrapped, `[null]`, `[3]`.
  + round trips  − a wire form no other side reads; a generic type's form changes with its instance
Why A: a null that reads back as absent is a bug found in production; the states a program means are two or three, and a struct, an enum or `serde::Presence` names them. Confidence: high; a format with a null of its own a level (none of JSON, MessagePack, TOML, YAML) would change it. Easiest to reverse: A (accepting later breaks nothing).

### Question 319: `http::Response.json` given a `String` (answered: B)

A `String` is written as one JSON string, as every `serde::Serialize`; the docs of `json` and `bytes` say which to use for text already in JSON. Why B: a rule on a valid call needs a silent wrong result to prevent, and a quoted string is what the type says; one rule per `std` function is what [One way per job](README.md#principles) leaves to the docs. Question 320, which values the refusal covered, closed with it.

### Question 321: an array at the top or as an item of the walk

A `[32]u8` digest or a `[4]u32` has no line in `std`: Kova has no length parameter, so `fn [N]T.deserialize` can't be written in Kova, and `json::serialize(digest)` or `json::deserialize<List<[2]u32>>(own text)` is refused, as an array field is (`wire-type`).
- **A: out of the walk** (recommended): fix a struct of the program's own around it, its functions by hand.
  + nothing new; refused at compile time, never wrong  − a digest or a fixed vector goes through a struct
- **B: the line states it and the compiler writes its functions**, as it writes `==` for an array: a list of `N` items, another count refused.
  + `[4]u32` and `List<[2]u32>` just work  − the one line whose bodies aren't Kova; `[N]u8` then needs the bytes rule `List<u8>` has
Why A: no program in the cases or the dry run writes an array to a format, and B only accepts more, later. Go writes arrays as JSON lists (`[N]byte` too, unlike `[]byte`); Rust's serde as fixed-length sequences. Confidence: medium; a program that sends fixed-size vectors (coordinates, digests as numbers) would change it. Easiest to reverse: A (B accepts more).

### Question 322: a mark on a type that names neither interface

`#key` on a struct that implements neither `serde::Serialize` nor `serde::Deserialize`: nothing reads it. It comes up when `implements` is forgotten, or a type is taken off the wire with its marks left.
```kova
struct Note {
    text: String #key("text"),      // A: unread-mark   B: accepted, nothing written
}
```
- **A: an error, `unread-mark`** (recommended), at the first mark; fix: the marks removed, or the `implements`.
  + a forgotten `implements` is caught at the type, not at a call; one rule with `manual-mark` (a mark nothing reads is an error)  − a type taken off the wire loses its marks, to put back with it
- **B: inert**: the marks mean nothing until the type names an interface.
  + no edit to take a type off the wire  − a mark that does nothing, and nothing says so
Why A: a mark that changes nothing is a reader's trap; Go's struct tags are inert, and a misspelt tag is a classic silent bug there. Confidence: medium; programs that keep marked types off the wire on purpose would change it. Easiest to reverse: B (an error removed breaks nothing).

### Question 323: a `serde::Presence` field with no default

An update request's `serde::Presence` field tells an absent key from a null. On the wire an absent key is `Absent` whatever the declaration says; the question is what the declaration says, and so what a struct literal needs. A default other than `Absent` is refused either way (`presence-default`).
```kova
struct UpdateCustomer implements serde::Deserialize {
    phone: serde::Presence<String> #key("phone"),                                    // A: accepted   B: presence-default
    limit: serde::Presence<u64> = serde::Presence<u64>.Absent #key("limit"),          // both
}
let update = UpdateCustomer{ phone: serde::Presence<String>.Null, .. }               // A: phone given, or an error
```
- **A: no default needed** (recommended): the type says the key may be absent; a literal gives every field without a default, as for any field.
  + a variant's field, which can't have a default, may be a `serde::Presence` as well  − the wire's rule for it isn't the literal's (absent, yet no default)
- **B: the default `Absent` required on a struct's field** (`presence-default`); none in a variant.
  + "a default may be absent, none is required" holds for every field  − `= serde::Presence<String>.Absent` on every such line; a variant's field needs a rule of its own
Why A: one rule a type, not a field, and no boilerplate a line. Confidence: medium; update types whose literals keep naming every `serde::Presence` would change it. Easiest to reverse: B (dropping the requirement later breaks nothing; adding it breaks the types without one).

### Question 324: the names of the reader's byte and of the step that stamps it

A format reports where its reader stands, and its entry point stamps that byte on an error the type side made without one. Only format authors write either name; everyone reads the result, `qty: integer out of range (byte 22)`.
```kova
let value = read(mut reader)
if value.error != null {
    return serde::locate(mut reader, value.error)      // B: serde::with_offset(mut reader, value.error)
}
fn (r: mut Reader)->offset() usize { return r.last }    // B: ->last_offset()
```
- **A: `offset()`, `locate`** (recommended): the method gives exactly what lands in `DocumentError.offset`.
  + one word for one value, as the error's field  − `offset()` may be read as the cursor (after the value), not where the last value began
- **B: `last_offset()`, `with_offset`**: says it is the last thing read's byte.
  + a format author can't mistake it for the cursor  − longer; "last" is a detail the doc comment already carries
Why A: it names what the error's field holds, and the shared format tests check the stamp. Go names an error's byte `Offset` (`json.SyntaxError`, `UnmarshalTypeError`) and its cursor `Decoder.InputOffset()`. Evidence: MessagePack's reader kept its last byte apart from the cursor from the doc comment alone; the cursor returned instead fails the tests. Confidence: medium. Easiest to reverse: either; both are two lines in each format and one in `std::serde`.

### Question 325: where a fault in a document embedded as text points

`{"payload":"{\"qty\":true}"}` holds a second document. The `payload` type reads a `Line` from that text:
```kova
let line = try serde::read_embedded(mut d, json::deserialize<Line>)
// A: payload.qty: expected an integer (byte 21)
// B: payload: embedded document: qty: expected an integer (byte 7) (byte 11)
```
- **A: rebase the byte and join the paths**: one path and byte in the outer input.
  + one location to look at  − adding offsets gives the wrong byte after an escape; exact mapping needs the format
- **B: outer `Invalid`, the inner fault in the message** (recommended).
  + the outer location is exact in every format  − the inner path and byte aren't structured fields
Why B: the decoded text and its encoding are different inputs. As with Go's custom `UnmarshalJSON`, the wrapper decides how to expose a fault from a separate decode. Confidence: high; a caller that inspects the inner fault would favor a structured cause. Easiest to reverse: B (one helper wraps the fault).

### Question 326: the fault for a value of another kind where bytes are read

JSON's bytes are base64 text, so a number there is `ExpectedText`; MessagePack's are a kind of their own, `bin`. Format authors pick the fault; everyone reads it.
```kova
let blob = try serde::field(mut d, "blob", serde::read_bytes)   // MessagePack {"blob": "AQL/"}, a str
// A: blob: invalid bytes (byte 6)            B: blob: expected bytes (byte 6)
```
- **A: `InvalidBytes`**, the fault formats already have for bytes they can't decode.
  + no new fault  − says the bytes are damaged, where the value isn't bytes at all
- **B: `Fault.ExpectedBytes`** (recommended), "expected bytes", for a format whose bytes are a kind of their own; JSON keeps `ExpectedText`.
  + an `Expected…` for `Kind.Bytes`, as Rust's serde ("expected a byte array")  − one more fault
Why B: the message names what was wanted, as every other mismatch's does. Confidence: high; a format where bytes and text are one kind (YAML's `!!binary`) wouldn't change it. Easiest to reverse: either.

### Question 327: what `testing::expect_wire` compares

Whether its text must be the compact JSON byte for byte, or any JSON that means the same, decides what a test may write and what it catches.
```kova
testing::expect_wire(line, "{\"sku\":\"A-1\",\"qty\":2}")               // A and B
testing::expect_wire(line, """{ "qty": 2, "sku": "A-1" }""")            // B only: spaces, another key order
```
- **A: the compact text, exactly** (recommended): the bytes `json::serialize` writes.
  + key order, a number's spelling (`12.5` vs `1.25e1`) and a null written vs left out are all pinned; the failure is two texts and a byte  − a long type's text is one long line in the test
- **B: equal as JSON**: both read as `json::Value` and compared, as testify's `JSONEq`.
  + a test may lay the text out for people  − a reordered key or a respelt number passes; the failure shows two trees, not where the bytes part
Why A: what a client sees is the bytes; Go's own `encoding/json` tests compare exact output, `JSONEq` is a library's. Confidence: medium; long fixtures written unreadably in tests would change it (B as a second name). Easiest to reverse: either.

### Question 328: where `json::Value` keeps its container payloads

A list or map holds many values, most often scalars; each slot must fit the largest inline variant.
- **A: both container payloads behind `indirect`** (recommended): one allocation a list or object keeps slots at 32 bytes on x86-64; a literal can't borrow an existing payload for a call.
- **B: box the map only**: a list saves one allocation and its literal can borrow, but every slot is 40 bytes.
Why A: a list-heavy document pays once a container, not extra bytes for every item. Rust's `serde_json::Value` boxes its map but can keep its smaller vector inline. Confidence: medium; measurements on many tiny arrays could favor B. Easiest to reverse: either, one field.

### Question 329: `json::Value`'s accessors

How a program reads a free-form part: which lookups `json::Value` has and their names. Each returns null for another kind; a program tests each step (no `?.`).
```kova
let plan: ?json::Value = event.metadata.get("plan")     // a Map's own get
let seats: ?json::Value = data.get("seats")              // A, B
let first: ?json::Value = tags.item(0)                   // A    B: tags.at(0)
let n: ?String = seats.number()                          // A    B: seats.as_i64()  (?i64)
```
- **A: `get(key)`, `item(i)`, `text()`, `number()`, `boolean()`, `is_null()`** (recommended): a view of each variant's content; a number is its text, parsed by the program (`u32.parse(n)`).
  + six names; nothing rounds or narrows behind the reader's back  − `u32.parse` and its null test at each number; `boolean()`, as `bool` names a type
- **B: serde_json's names, `at(i)`, `as_i64()`, `as_u64()`, `as_f64()`, `as_bool()`, `as_str()`**.
  + familiar to Rust writers; a number in one call  − `at` panics elsewhere in `std` (`Map.at`); four number readers, each choosing a width the program then converts
Why A: one accessor a variant; a number's width is the program's choice, as `u32.deserialize`'s is a type's. Confidence: low; programs reading many numbers out of `Value`s would change it (a `u64()` …). Easiest to reverse: either; adding names breaks nothing.
