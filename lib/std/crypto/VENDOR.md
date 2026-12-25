# Vendored C of `std::crypto`

`hacl/` holds a subset of HACL\*, the verified C of the primitives the family wrappers call, and Vale's verified assembly of AES-GCM, which the `vale_*.S` wrappers assemble on x86-64 alone, for Linux and for Windows, whose calling convention has a file of its own. Nothing in it is edited; `hacl/config.h`, which HACL\*'s `configure` writes for its machine, is ours: Vale on x86-64 Linux and Windows, no vector code.

- Repository: https://github.com/hacl-star/hacl-star, commit `f557259007db9933442dde10aa995c1b00bd3446` (2026-10-29, `main`), fetched 2026-11-19.
- Licences: the generated files (`Hacl_*`, `EverCrypt_*`) carry the MIT licence in their header, as `dist/LICENSE.txt` gives it (`hacl/LICENSE.txt`); karamel's headers say "Apache 2.0 and MIT"; `Lib_Memzero0.c` and `lib_memzero0.h`, written by hand, carry none, nor do `libintvector.h`, `lib_intrinsics.h`, `evercrypt_targetconfig.h` and Vale's `.S`, so the repository's licence, Apache-2.0 (`LICENSE` at its root, `hacl/LICENSE`), is theirs. Also keep the OpenSSL and SSLeay terms below.
- HACL\* is in maintenance mode: fixes only. The seam (`c.h`, the family wrappers) is where a primitive is replaced.

Files, by where they are in the repository:

| Here | There |
|---|---|
| `hacl/Hacl_*.c` and `.h`: `AEAD_Chacha20Poly1305`, `Chacha20`, `MAC_Poly1305`, `Curve25519_51`, `HMAC`, `HKDF`, `Hash_SHA2`, `Hash_SHA1`, `Hash_MD5` (`crypto::sha1`, `md5`, HMAC-SHA-1, through their block functions, as SHA-2's), and `Hash_SHA3`, `Hash_Blake2b`, `Hash_Blake2s`, which `Hacl_HMAC.c` calls (a program's link drops what `std` doesn't reach); `P256`, `RSAPSS`, `Bignum64`, `Bignum` (signatures); `hacl/Hacl_Streaming_Types.h`, `Hacl_Krmllib.h`, `Hacl_IntTypes_Intrinsics.h`, `lib_intrinsics.h` (`hacl/config.h` sets no `HACL_CAN_COMPILE_INTRINSICS`: the portable carries), `Lib_Memzero0.c`, `lib_memzero0.h` | `dist/gcc-compatible/` |
| `hacl/internal/`: `Hacl_Hash_SHA2.h`, `Hacl_Streaming_Types.h`, `Hacl_Krmllib.h`, and of the sources above `Hacl_Chacha20.h`, `Hacl_MAC_Poly1305.h`, `Hacl_Curve25519_51.h`, `Hacl_Bignum25519_51.h`, `Hacl_HMAC.h`, `Hacl_Hash_MD5.h`, `Hacl_Hash_SHA1.h`, `Hacl_Hash_SHA3.h`, `Hacl_Hash_Blake2b.h`, `Hacl_Hash_Blake2s.h`, `Hacl_Impl_Blake2_Constants.h`, `Hacl_P256.h`, `Hacl_P256_PrecompTable.h`, `Hacl_Bignum.h`, `Hacl_Bignum_Base.h` | `dist/gcc-compatible/internal/` |
| `hacl/krml/lowstar_endianness.h`, `hacl/krml/internal/types.h`, `target.h`, `compat.h` | `dist/karamel/include/krml/` |
| `hacl/FStar_UInt128.h`, `fstar_uint128_gcc64.h`, `FStar_UInt_8_16_32_64.h`, `LowStar_Endianness.h` | `dist/karamel/krmllib/dist/minimal/` |
| `hacl/EverCrypt_*.c` and `.h`: `AEAD` (AES-GCM, through Vale), `AutoConfig2` (what the CPU has), `Chacha20Poly1305` (which `EverCrypt_AEAD.c` names; `std` calls HACL\*'s own); `hacl/EverCrypt_Error.h`, `Hacl_Spec.h`, `Hacl_AEAD_Chacha20Poly1305_Simd128.h`, `_Simd256.h` (included, no vector code compiled), `libintvector.h`, `evercrypt_targetconfig.h`; Vale's `hacl/aesgcm-x86_64-linux.S`, `cpuid-x86_64-linux.S` | `dist/gcc-compatible/` |
| Vale's `hacl/aesgcm-x86_64-mingw.S`, `cpuid-x86_64-mingw.S`, for Windows: Win64's argument registers, `xmm6` to `xmm15` saved, no unwind tables | `dist/vale/` |
| `hacl/internal/`: `EverCrypt_AEAD.h`, `Vale.h`, `Hacl_Spec.h` | `dist/gcc-compatible/internal/` |
| `hacl/LICENSE` | `LICENSE` |
| `hacl/LICENSE.txt` | `dist/LICENSE.txt` |

`hacl/aesgcm-x86_64-linux.S` and `aesgcm-x86_64-mingw.S` have no header, but most of each is Vale’s port of OpenSSL 1.1.1-dev's `aesni-gcm-x86_64.pl`: its sources, `vale/code/crypto/aes/x64/Vale.AES.X64.GCMencryptOpt.vaf` and `GCMdecryptOpt.vaf`, are built on `vale/code/thirdPartyPorts/OpenSSL/aes/`, whose code that directory's `README.md` puts under the OpenSSL and SSLeay licences. Keep both licence texts and acknowledgements from that `README.md` with source and binary distributions, including programs linking this assembly. They are in `THIRD_PARTY_NOTICES.md`, shipped in the release archives. `cpuid-x86_64-*.S` are Vale's own. Vale's SHA-256 is such a port too, and isn't here so that a program that only hashes carries none of it; don't copy it back.

`sha256.c` hashes the blocks of a one-shot SHA-256, a stream and an HMAC in the CPU's SHA-256 instructions where `cpu.c` finds them, by [SHA-Intrinsics](#sha-intrinsics), and in HACL\*'s C elsewhere. It borrows HACL\*’s streaming state. The dispatch, the padding and the buffering here are tested, not verified. `-DKOVA_CRYPTO_SHA256_PORTABLE` forces the HACL\* C. Initialization, HKDF-Expand and the signatures' own hashing always use C.

karamel's headers sit beside HACL\*'s, so one directory on the include path, `hacl/`, finds every header the sources include: the build adds each standard-library C source directory to the include path.

To refresh this subset or add files for a primitive:

```sh
git clone https://github.com/hacl-star/hacl-star && cd hacl-star && git checkout <commit>
# copy each file of the table from its place there, then each `#include "…"` it names that isn't here
```

A target's Vale `.S` goes into its `vale_*.S` wrapper under its `#if`, with `hacl/config.h`'s `HACL_CAN_COMPILE_VALE` for it. Then compile each source with GCC at `-O2` to check for missing headers, then run the cryptography tests and the Wycheproof suite.

## fiat-crypto

`fiat/` holds fiat-crypto's generated P-384 arithmetic, which `p384.c` includes (its functions are `static`): the field modulo p (`p384_64.c`) and the scalars modulo the group's order n (`p384_scalar_64.c`), 64-bit Montgomery form, `unsigned __int128` required. Nothing in it is edited. The group law, inversion and ECDSA's verification over it are Kova's (`p384.kova`).

- Repository: https://github.com/mit-plv/fiat-crypto, commit `3d2880ef2803faa9385589a81a835d5828eb3d38` (2026-11-11, `master`), fetched 2026-11-19.
- Licence: MIT OR Apache-2.0 OR BSD-1-Clause, at the user's choice; the three as the repository gives them, `fiat/LICENSE-MIT`, `LICENSE-APACHE`, `LICENSE-BSD-1`.

| Here | There |
|---|---|
| `fiat/p384_64.c`, `fiat/p384_scalar_64.c` | `fiat-c/src/` |
| `fiat/LICENSE-MIT`, `LICENSE-APACHE`, `LICENSE-BSD-1` | the root |

To refresh: the same files from another commit (`https://raw.githubusercontent.com/mit-plv/fiat-crypto/<commit>/<path>`), then the cryptography tests and the Wycheproof suite.

## SHA-Intrinsics

`sha-intrinsics/` holds SHA-256's block function in the CPU's own instructions, C with intrinsics, which `sha256.c` includes: `sha256-x86.c` on x86-64 Linux and Windows and `sha256-arm.c` on arm64, macOS and Linux alike. Nothing in them is edited. `sha256.c` compiles this one function for the instructions and the rest for the baseline. On x86-64, `cpu.c` asks CPUID for the SHA extensions, SSSE3 and SSE4.1. Every Apple-silicon Mac has ARMv8's; on Linux the kernel says whether this CPU does (`getauxval`). Clang before 16 can't compile one function for ARMv8's on Linux, so there it gets the portable C.

Unlike HACL\*, neither file is formally verified. HACL\* has no SHA-256 for ARMv8's instructions, and Vale's for x86-64 is [under OpenSSL's old licence](#vendored-c-of-stdcrypto). They are widely used, Bitcoin Core's being based on them, and tested here against FIPS 180-4's examples, Wycheproof's vectors, Python's `hashlib` and the portable C on the same inputs. They are written to take the same time whatever the data, which is neither proved nor measured: the only branch is the loop over the blocks, every address is the input's, the state's or a constant's, and Intel lists every instruction the x86-64 one computes with, `SHA256RNDS2`, `SHA256MSG1` and `SHA256MSG2` among them, as [data-operand-independent](https://www.intel.com/content/www/us/en/developer/articles/technical/software-security-guidance/resources/data-operand-independent-timing-instructions.html).

- Repository: https://github.com/noloader/SHA-Intrinsics, commit `d03795497f3e4576083fc2cd8fe0b924f24d0bb2` (2026-01-07, `master`); `sha256-arm.c` fetched 2026-12-23, SHA-256 `7b6af514eced4bf8fc3195a727f5b0e9dd285c193dd12ba969e07bedc4ae2204`; `sha256-x86.c` fetched 2026-12-25, SHA-256 `8e476fea360db2d3df0d381fe371c60aeda2d40df36d25ff91c6d4fb0e81636a`.
- Licence: public domain, by each header. `sha256-x86.c`: "Written and place in public domain by Jeffrey Walton. Based on code from Intel, and by Sean Gulley for the miTLS project." `sha256-arm.c`: "Written and placed in public domain by Jeffrey Walton. Based on code from ARM, and by Johannes Schneiders, Skip Hovsmith and Barry O'Rourke for the mbedTLS project." The repository has no separate licence file.
- What they are based on has licences of its own, and both follow it so closely that its notices are kept too:
  - `sha256-x86.c` and Intel's sample `intel_sha_extensions_sha256_intrinsic.c` (Sean Gulley, July 2013), BSD-3-Clause, compared with FreeBSD's copy, `sys/crypto/aesni/intel_sha256.c` at `fdafd315ad0d0f28a11b9fb4476a9ab059c62b92`: the same 151 intrinsics with the same constants in the same order, but for where the byte mask is set and unaligned stores of the state. `LICENSE-INTEL` is that file's text.
  - `sha256-arm.c` and `library/sha256ce.c` of https://github.com/CriticalBlue/mbedtls at `18562bb06d2c71ed0acb91bc8755e04e4f964e1a` (2016-02-22, Skip Hovsmith), copyright ARM Limited, Apache-2.0: the 71 intrinsics of the rounds are the same in the same order; the loop over several blocks and the constants' loads in place are Walton's. `LICENSE-MBEDTLS` is that file's header, then the repository's `apache-2.0.txt`; it has no `NOTICE` file to pass on.

To refresh: the same files from another commit, then the streaming and one-shot hash cases, with the portable run, on both architectures.

## BearSSL

`bearssl/` holds BearSSL's constant-time AES and GHASH, which `aes_gcm.c` includes and runs AES-GCM with wherever Vale's assembly doesn't run: on every target but x86-64 Linux and Windows (`hacl/config.h`'s `HACL_CAN_COMPILE_VALE`), and on an x86-64 CPU without its instructions, which `cpu.c` asks once a process. Compiled with `-DKOVA_CRYPTO_AES_PORTABLE`, that check answers no, as the AES-GCM test case's second run does on x86-64 Linux. Nothing in it is edited. AES is bitsliced over 64-bit words (`aes_ct64`), in counter mode, and GHASH is integer multiplications whose carries can't reach the bits kept (`ghash_ctmul64`): no table is looked up by a secret, and no branch depends on one. GCM over the two is `aes_gcm.c`'s, not BearSSL's `gcm.c`, which calls the cipher through a table of functions cast to another type: undefined behaviour in C that the sanitizers stop at. Unlike the rest of `std::crypto`, this C is not formally verified: it is tested, against the specification's examples, Wycheproof and another implementation.

- Source: release 0.6 (2018-08-14), https://bearssl.org/bearssl-0.6.tar.gz, SHA-256 `6705bba1714961b41a728dfc5debbe348d2966c117649392f8c8139efc83ff14` (as Void Linux's and FreeBSD's packages record it), fetched 2026-12-08; the same tree as tag `v0.6`, commit `8ef7680081c61b486622f2d983c0d3d21e83caad`, of https://www.bearssl.org/git/BearSSL. The repository's later commits, to 2026-04, change none of the `.c` files here.
- Licence: MIT, `bearssl/LICENSE.txt`, as each file's header gives it.
- Its functions are global, so `crypto_names.h` renames them as HACL\*'s, and `inner.h`'s macros (`MUL`, `GE`, …) would reach any code after it, so `aes_gcm.c` includes it last. `aes_gcm.c` sets `BR_LE_UNALIGNED` and `BR_BE_UNALIGNED` to 0, so that bytes are read one at a time on every target: on x86 `inner.h` would read words through pointers a caller may not have aligned. Only what the four AES-GCM functions call is linked.

| Here | There |
|---|---|
| `bearssl/aes_ct64.c`, `aes_ct64_enc.c`, `aes_ct64_ctr.c` | `src/symcipher/` |
| `bearssl/ghash_ctmul64.c` | `src/hash/` |
| `bearssl/dec32le.c`, `enc32le.c` (the counter mode's byte order) | `src/codec/` |
| `bearssl/inner.h`, `config.h` | `src/` |
| `bearssl/bearssl.h`, `bearssl_*.h` (`bearssl.h` includes every one) | `inc/` |
| `bearssl/LICENSE.txt` | the root |

To check the tree against the pin, in this directory (prints nothing):

```sh
d=$(mktemp -d) && curl -sSfL -o "$d/bearssl-0.6.tar.gz" https://bearssl.org/bearssl-0.6.tar.gz
echo "6705bba1714961b41a728dfc5debbe348d2966c117649392f8c8139efc83ff14  $d/bearssl-0.6.tar.gz" | sha256sum -c --quiet -
tar xzf "$d/bearssl-0.6.tar.gz" -C "$d"
for f in bearssl/*; do cmp "$f" "$(find "$d/bearssl-0.6" -name "$(basename "$f")")"; done
```

To refresh: the same files of another release, then the AES-GCM test case, with its portable run, and the Wycheproof suite, built with `--sanitize` and `CC='clang -DKOVA_CRYPTO_AES_PORTABLE'` to take the portable C (a pure program links the shipped objects, which take Vale on an x86-64 Linux CPU with its instructions). A target's own AES-GCM instructions (ARMv8's) come only where measured worth their code.

## mlkem-native

`mlkem/` holds mlkem-native's portable C of ML-KEM (FIPS 203), with its SHA-3, which `mlkem768.c` includes whole (`mlkem_native.c`, which includes the rest), configured there: ML-KEM-768, every function `static` but its SHA-3's, global under the prefix `kova__crypto_mlkem_`, the module's own namespace (`crypto_names.h`); the deterministic key pair and decapsulation alone (no randomness of its own: the 64-byte seed is `Secret.random`'s; no encapsulation), no native backend, no pairwise test. Nothing in it is edited.

- Repository: https://github.com/pq-code-package/mlkem-native, release `v2.0.0`, commit `d1b2fe782888bdb761a50336012923180be7f502` (2026-08-07), fetched 2026-11-20.
- Licence: Apache-2.0 OR ISC OR MIT, at the user's choice, each file's SPDX line; `mlkem/LICENSE`, the three as the repository gives them.
- Releases: semantic versions with release notes (`gh release list -R pq-code-package/mlkem-native`); `release/v1.3` takes fixes until February 2027, v2 is the line followed.

| Here | There |
|---|---|
| `mlkem/mlkem_native.c`, `mlkem_native.h`, `mlkem_native_config.h` | `mlkem/` |
| `mlkem/src/*.c`, `*.h`, `zetas.inc` | `mlkem/src/` (not `native/`) |
| `mlkem/src/fips202/*.c`, `*.h` | `mlkem/src/fips202/` (not `native/`) |
| `mlkem/LICENSE` | `LICENSE` |

To check the tree against the pin, in this directory (prints only `Only in mlkem: LICENSE`; `LICENSE` diffs empty):

```sh
git clone --depth 1 --branch v2.0.0 https://github.com/pq-code-package/mlkem-native /tmp/mlkem-native
git -C /tmp/mlkem-native rev-parse HEAD     # d1b2fe782888bdb761a50336012923180be7f502
diff -r -x native -x README.md -x mlkem_native_asm.S /tmp/mlkem-native/mlkem mlkem
diff /tmp/mlkem-native/LICENSE mlkem/LICENSE
```

To refresh: the same files of another release (`git clone --branch <tag>`), then the ML-KEM known-answer tests, TLS key schedule and TLS 1.3 tests, sanitized TLS and cryptography tests, and the interoperability suites. A target's backend (`native/`, assembly HOL Light proves) comes with the target, under `MLK_CONFIG_USE_NATIVE_BACKEND_*`.

### Why mlkem-native, not libcrux

Compared 2026-11-20: mlkem-native `v2.0.0`; libcrux's C of `libcrux-ml-kem-v0.0.12` (`libcrux-ml-kem/extracts/c_header_only`, extracted from its Rust at libcrux `c864b092`). Measured here: ML-KEM-768, portable C, x86-64, gcc 15 `-O2`, Wycheproof's `mlkem_768_test.json` (the suites' pin, its 161 tests of a seed and a ciphertext of the right lengths).

| | mlkem-native | libcrux |
|---|---|---|
| Proved | CBMC, on the C compiled here: memory safety and no integer overflow, all of `mlkem/src` and its SHA-3; HOL Light: the AArch64 and x86-64 assembly (unused here) correct, memory-safe, constant time | hax + F\*, on the Rust: panic freedom and correctness against FIPS 203 for most of portable and AVX2 (its `proofs/verification_status.md`: `ind_cpa`, `sampling`, `matrix` not yet); the C is Charon, Eurydice and KaRaMeL's unverified translation of it |
| Not proved | the C's functional correctness: tested (its known answers, ACVP, Wycheproof in its CI) | the translation to C, and the modules above |
| How it vendors | hand-written C90, 34 files, 10,400 lines, one `#include` with `#define`s; no tool | generated headers, 22,200 lines (portable + AVX2) and its own karamel headers, under the names HACL\*'s `krml/` has, of another revision; regenerating needs Charon, Eurydice, KaRaMeL at pinned revisions; vendoring the output needs none |
| `-Wall -Wextra -Werror`, gcc 15 and clang | clean (`-pedantic` too) | 25 (gcc) and 14 (clang) `-Wunused-parameter`: the strict-warning build needs a `#pragma` to suppress those warnings |
| ASan + UBSan (clang), Wycheproof's 161 | clean, all pass | clean, all pass |
| Size, speed (key pair + decapsulation) | 18.7 KB of code, 72 µs | 91.7 KB, 142 µs |
| Another target | the same portable C; AArch64, AVX2, RISC-V, POWER backends, the first two proved | portable and AVX2 C; NEON in Rust only |
| Licence | Apache-2.0 OR ISC OR MIT | MIT OR Apache-2.0 |
| Releases | semantic versions, notes, a fix-only branch per major | crate tags (`libcrux-ml-kem-v0.0.x`, 0.0.11 2026-10, 0.0.12 2026-11), the C regenerated in tree; no release of the C |
| Known answers shipped | its own per level (`test/test_vectors`), KAT digests (`gen_KAT`, `META.yml`), ACVP and Wycheproof clients | NIST KATs and Wycheproof in the Rust crate's tests, a C test of them |
| Ships in | AWS-LC (rustls's default provider), liboqs | NSS (Firefox), OpenSSH |

Taken: mlkem-native. Its proofs are on the C `std` compiles, where libcrux's stop at the Rust above a translation; it builds unchanged under `-Werror`, a fifth the size and twice the speed; a second target keeps the same C, or takes a proved backend. Its cost: no proof that the C computes ML-KEM, which the known answers carry (the upstream vector and three of Wycheproof's), and the suites' handshakes, which agree with OpenSSL 3.5's ML-KEM (`-Dsuite=openssl`) and Go's (BoGo's runner).
