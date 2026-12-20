# JSON and MessagePack cases

Keep these packages separate so native test entries and program runs do not share one deadline across both formats. Keep shared schema and MessagePack fixtures in sync where copied. `serde_json` is still the substring filter for all these cases.

| Case | Coverage |
| --- | --- |
| `serde_json` | Exact wire text, typed JSON round trips, and JSON writer counts |
| `serde_json_refusals` | Faults, paths, and JSON depth |
| `serde_json_value` | JSON values, ownership, and value round trips |
| `serde_json_formats` | Written witnesses, write faults and depth, and MessagePack writer counts |
| `serde_json_formats_embedded` | Embedded reads, errors, and reader depth |
| `serde_json_formats_values` | Optional and built-in fields across formats |
| `serde_json_msgpack` | MessagePack forms, numbers, and round trips |
| `serde_json_msgpack_refusals` | MessagePack faults, depth, and reader callbacks |
| `serde_json_msgpack_value` | MessagePack value round trips and numeric text |
