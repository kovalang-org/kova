---
id: json-and-serde
title: JSON and Serde
section: recipes
summary: Struct and enum JSON via #key and #value marks, optional and Presence fields, hand-written serialize, json::Value, expect_wire
aliases: [json, serde, serialize, deserialize, marshal, unmarshal, encode, decode, parse, wire, presence, omit_null, key, value, null, strict, base64]
---

# JSON and Serde

- [Structs](#structs): Derive JSON reading and writing for structs with `std::serde`.
- [Optional Fields](#optional-fields): Use optionals and defaults to handle absent fields.
- [Enums](#enums): Choose the tag and payload representation for an enum.
- [Dynamic JSON](#dynamic-json): Use `json::Value` for JSON whose shape is not known in advance.
- [Custom Codecs](#custom-codecs): Write your own codec when the default shape does not fit.
- [Wire Tests](#wire-tests): Use `testing::expect_wire` to pin the JSON and check a round trip.

`std::serde` is the format-neutral walk between a value and a document; `std::json` is the JSON format on it.

## Structs

- `implements serde::Serialize` (write), `serde::Deserialize` (read), or both. The compiler writes the function for each interface named, from the marks. `kova doc --src Order.serialize` shows what it wrote.
- Every field needs `#key("wire name")` (`missing-key`). There is no `#skip`: a response that must leave a field out is a struct of its own.
- `json::serialize(v)` (compact) and `json::serialize_indented(v, 2)` give `String!serde::SerializeError`. An indent of zero panics. Encoding and decoding allow up to 64 nested arrays and objects.
- `json::deserialize<T>(own text)` reads a `T!serde::DocumentError`. It skips unknown keys; `json::deserialize_strict<T>` refuses them (`UnknownKey`). Both refuse a known key twice and data after the value. A missing key takes the field's default; a field without one is required (`Missing`) unless it is a `serde::Presence`.
- `${err}` of a `serde::DocumentError` reads `path: problem (byte N)`. `err.fault` is a `serde::Fault` to compare with `==`. Wrapping it in your own error type: `kova doc errors#propagation`.
- Field types: numbers, `bool`, `String`, `?T`, `List<T>`, `Set<T>`, `Map<String, T>`, `json::Value`, and types that implement the interface. A type with no wire form (an array, a map with non-`String` keys) is `wire-type`.
- `u128`, `i128`, `u256` and `i256` are written as quoted decimal text, even `"7"`, so readers that use floats don't lose digits. On input, use quoted decimal text or a JSON integer, not a fraction or exponent. For hex, read a `String`, strip any `0x` and call the unsigned type's [`parse_hex`](types.md#conversions).
- A `List<u8>` field is bytes, written as base64; use `List<u16>` for small numbers. `u8` itself is not `serde::Serialize`. An integer literal has no type to write: `json::serialize(u32(7))`.
- A hand-written `fn (v: T).serialize(s: mut serde::Serializer) !serde::SerializeError` or `fn T.deserialize(d: mut serde::Deserializer) T!serde::DeserializeError` replaces the compiler's for that interface; refuse a value with `return serde::invalid("why")`. Marks nothing reads are `manual-mark`. The `Serializer` and `Deserializer` interfaces are experimental and may change.

```kova
import std
import std::json
import std::serde
import std::testing

struct Order implements serde::Serialize, serde::Deserialize, std::Equality {
    id: u64 #key("id"),
    customer_name: String #key("customerName"),
    qty: u32 = 1 #key("qty"),
}

test "orders read and write" {
    let order: Order = try json::deserialize<Order>("{\"id\":7,\"customerName\":\"Ada\"}")
    testing::expect(try json::serialize(order) == "{\"id\":7,\"customerName\":\"Ada\",\"qty\":1}")
    let bad: Order!serde::DocumentError = json::deserialize<Order>("{\"id\":\"7\"}")
    testing::expect("${bad.error}" == "id: expected an integer (byte 6)")
}
```

## Optional Fields

| Field | Key missing | `null` read | Written |
|---|---|---|---|
| `x: ?T #key("x")` | `Missing` error | null | `"x":null` |
| `x: ?T = null #key("x")` | null | null | `"x":null` |
| `x: ?T = null #key("x", omit_null)` | null | null | key left out when null |
| `x: T = d #key("x")` | `d` | error | always |
| `x: serde::Presence<T> #key("x")` | `Absent` | `Null` | left out when `Absent` |

- `omit_null` is only allowed on a `?T = null` field.
- `??T` has no wire form. Use `serde::Presence<T>` (`Absent`, `Null`, `Value{ value }`, made by `Presence<T>.of(v)`) when "missing" and `null` differ, as in a PATCH body: `match` on it, or test `p.is_present()`.

```kova
import std
import std::serde
import std::testing

struct UserPatch implements serde::Serialize, serde::Deserialize, std::Equality {
    name: ?String = null #key("name", omit_null),
    phone: serde::Presence<String> #key("phone"),
}

test "missing, null and a value are three cases" {
    testing::expect_wire(
        UserPatch{ name: "Grace", phone: serde::Presence<String>.Absent },
        "{\"name\":\"Grace\"}",
    )
    testing::expect_wire(UserPatch{ phone: serde::Presence<String>.Null, .. }, "{\"phone\":null}")
}
```

A `serde::Presence` field needs no declared default for the decoder to read a missing key as `Absent`. A default still matters when omitting that field in your own struct literal.

## Enums

- An enum without fields is a JSON string: each variant needs `#value("...")` (`missing-value`).
- An enum with fields is an object. `#key("type")` on the line above the enum names the tag key; each variant has a `#value` and each field a `#key`. On read, the tag may come anywhere in the object.
- An unknown tag or value is an `UnknownTag` error: `payment.type: unknown variant (byte 19)`.
- Other shapes (untagged, wrapped in a key) have no mark: use a struct of optional fields, or hand-written functions.

```kova
import std
import std::serde
import std::testing

#key("type")
enum Payment implements serde::Serialize, serde::Deserialize, std::Equality {
    Card #value("card") {
        last4: String #key("last4"),
    },
    Invoice #value("invoice"),
}

test "enums on the wire" {
    testing::expect_wire(Payment.Card{ last4: "4242" }, "{\"type\":\"card\",\"last4\":\"4242\"}")
    testing::expect_wire(Payment.Invoice, "{\"type\":\"invoice\"}")
}
```

## Dynamic JSON

`json::Value` holds any document: `Null`, `Bool{ value }`, `Number{ text }`, `Text{ value }`, `List{ items }`, `Object{ members }`. Use it for free-form fields (`data: json::Value #key("data")`, `Map<String, json::Value>`), or read a whole document with `json::deserialize<json::Value>(own text)`.

- Optional accessors give null for the wrong kind: `v.get(key)` and `v.item(i)` give `?json::Value`; `v.text()` and `v.number()` give `?String`; `v.boolean()` gives `?bool`. Test for `Value.Null` with `v.is_null()` (`bool`).
- There is no `?.` chaining: test each optional before the next call (`optional-value`), or `match`.
- A number keeps its text exactly as read; two are equal only when their texts are (`1.0` isn't `1`). Parse it with `u64.parse`, `f64.parse` and the like. An object keeps member order. `${v}` is compact JSON.
- A `?json::Value` field reads `null` as the optional's null, never `Value.Null`.

```kova
import std::json
import std::serde
import std::testing

fn order_id(text: own String) ?String!serde::DocumentError {
    let doc: json::Value = try json::deserialize<json::Value>(own text)
    let id: ?json::Value = doc.get("id")
    if id == null {
        return null
    }
    return id.number().clone()
}

test "order_id keeps the number's text" {
    testing::expect(try order_id("{\"id\":12345678901234567890}") == "12345678901234567890")
    testing::expect(try order_id("{\"id\":\"x\"}") == null)
}
```

## Custom Codecs

A serde mark needs a generated codec to read it. A marked type that declares neither interface is `unread-mark`: add the relevant `implements` or remove the mark.

In a manual codec, use `serde::write_field(mut s, key, value)` to write a key and value, `serde::next_field(mut d, keys, mut seen, required)` to find the next known field and check for duplicate or missing fields, and `serde::read_field<T>(mut d, key)` to read its value and attach the key to a decoding error. `seen` starts at zero; the `required` bits correspond to positions in `keys`.

For a scalar, call its reader, such as `u32.deserialize(mut d)`. To pass a reader as a callback, use the same function: `serde::list(mut d, u32.deserialize)`. A custom callback can accept a different wire form. `u8` has no `serde::Deserialize`: use `serde::read_u8(mut d)` for a single byte as a number and `serde::read_bytes(mut d)` for a byte sequence. A `List<u16>` reads a list of numbers, not bytes.

`serde::read_embedded(mut d, decode)` reads a string and runs a document decoder on it. For example, pass `json::deserialize<Order>` to read JSON carried inside a string. The helper maps document errors into `serde::DeserializeError`; a bare `try` on a document decoder cannot do that conversion (`try-wrap`).

JSON and MessagePack readers accept at most 64 nested containers; the 65th is `Depth`.

## Wire Tests

`testing::expect_wire(value, text)` checks that `value` writes exactly `text` (compact, byte for byte) and that `text` reads back equal to `value`. The type needs `serde::Serialize`, `serde::Deserialize` and `std::Equality`. A failure names the failed stage and, for different text, shows both with a caret where they part. For a type that is only written, use `testing::expect(try json::serialize(reply) == text)`.
