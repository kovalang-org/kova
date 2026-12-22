# Monocypher Argon2

- Release: [Monocypher 4.0.3](https://github.com/LoupVaillant/Monocypher/releases/tag/4.0.3), commit `ab2b16dd619ad5f6979a4fbe69cfa324a6fcc35f`.
- Archive: [monocypher-4.0.3.tar.gz](https://github.com/LoupVaillant/Monocypher/releases/download/4.0.3/monocypher-4.0.3.tar.gz). Published SHA-256 (GitHub asset digest): `8cc9bc341a66249016db9bd70e9142d8d0aef9945973744b1ac05dbc55d8ee66`.
- License: BSD-2-Clause OR CC0-1.0, `monocypher/LICENCE.md` and notices in both files.
- `monocypher/monocypher.c` and `.h` are deletion-only slices of upstream's `src/`: keep Argon2, its BLAKE2b and utility dependencies, and `crypto_verify32` and `crypto_wipe`. Other algorithms are not vendored. Function sections let the final link discard entry points it doesn't call. `glue.c` is Kova's, not upstream's.

On update, verify the published archive checksum, refresh the slice from upstream without editing the remaining function bodies, run the compiler's `system_cc` tests (RFC 9106 §5.3), the password hash tests (PHC interoperability), and the C warning checks with GCC and Clang. Check optimized compare and wiping on both compilers. The older Monocypher audit predates Argon2id; it does not cover this pin's Argon2id path.
