# Linux x86-64 C table vectors

These are the independent `src/c_table_fixture.zig` results at `bf4f071dd86bcbfc54c4b50fed24c07ceb5cd37a`, Zig 0.17.1 `zig build c-table-fixture`, executable SHA256 `cacf5e6589b7814feaab81af70d2f786527424051442a2033a240a78a4648d6e`. From a fresh copy of `../input` as `input/`, `LC_ALL=C SOURCE_DATE_EPOCH=1 c-table-fixture linux-x86_64 input/NAME.h NAME.wire` for `c` and `missing`. The fixture decoded and re-encoded both parts and checked them against its reader. Review changes against the headers and wire contract, never by updating from the pilot.

| Input | SHA256 |
|---|---|
| input/c.h | af62d456fe67c3164816f2a250df3b0d5c9c0b1cddabd391485125adde153883 |
| input/includes/included.h | 567cf3c539f9a0c26ac94134949ac8878942de457a093a73828aa5821d75d9d5 |
| input/local.h | 9db525d4fd1279e8607b184a3d93c1a02829b6a99650e9aa459bc2d78a702515 |
| input/missing.h | cb52448ec4b0a82153d36426be789f6d937aa43dfd05e0b07c913fe3f2265810 |

Each wire is `KCR 01` table then `KCP 01` receipt (hex files, 32 bytes per line). Both runs wrote the same 454 bytes in `target-check.txt`, including the final blank line: require 64-bit pointer, size and difference types and little-endian order.

- `c`: 6130 + 434 bytes. `covered` is shadowed, so `call_last` takes its slot before `call_first`, `local_call`, `legacy`. Includes the callback and bit fields, nested union, constants and macro probes. Portable trace in order: `c.h`, failed builtin `included.h` probe, `includes/included.h`, `local.h`.
- `missing`: 177 + 112 bytes. One diagnostic at `virtual\tname.h:71:10`, `'no-such-kova-c-table-header.h' not found`, no trace.
- Both profiles: `x86_64-linux-gnu`, native CPU present, `input/absent` absent then `input/includes` present. Receipt offsets [25,71) encode the capture machine's two length-prefixed CPU strings (`x86_64-linux.5.10...7.2-gnu.2.31`, `znver4`). On replay only those strings come from a separate C PROFILE request to the pinned archive, with no header read. At original receipt offsets 127, 270 and 359 the file stamps contain inode (8), size (8), mtime and ctime (12 each), little endian. Only inode and timestamps vary with the copy and come from `stat` before running the pilot. Sizes (892, 63, 53), content digests, flags and all other bytes stay fixed. No fields are masked in the actual output.
