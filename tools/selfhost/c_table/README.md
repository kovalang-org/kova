# Arm C table vectors

`linux-arm64/` and `macos-arm64/` hold the tables the independent `src/c_table_fixture.zig` wrote for those targets at `5d33f0e2e`, Zig 0.17.1 `zig build c-table-fixture`, x86-64 Linux executable SHA256 `65678bbfa2c77485d549fb5e22b3d5b7d6d3050ec8cf68d2364941b00a212c9a`. From a fresh copy of `input/`: `LC_ALL=C SOURCE_DATE_EPOCH=1 c-table-fixture TARGET input/NAME.h NAME.wire`, for `c` and `missing`. The same run for `linux-x86_64` reproduced the archived [x86-64 tables](linux-x86_64/README.md) byte for byte. `c-table-parity` checks these recorded bytes and never builds or reads the fixture, which serves only to record them again. Review changes against the headers and wire contract, never by updating from the pilot.

| Target | Differences from x86-64's 6130-byte `c` table |
|---|---|
| linux-arm64 | target, plain `char` unsigned |
| macos-arm64 | target, `long double` of 8 bytes, with the sizes and offsets it changes |

`missing` differs in the target alone. After the reader's profile, both receipts equal x86-64's byte for byte, so they are not stored twice: the check takes the x86-64 receipt, requires the target's native triple and fills in Linux’s host CPU strings from the pinned archive's own PROFILE request, and the file stamps from `stat`. On macOS the CPU is fixed, so the profile has no host CPU strings. The same reader checks a generated header against Apple Clang’s arm64 processor macros.
