#include <string.h>
#include "hacl/internal/Hacl_Streaming_Types.h"
#include "hacl/lib_memzero0.h"

// HACL* takes its inputs as `uint8_t *` and only reads them.
//
// The most bytes one call of HACL*'s block functions is given: their lengths are
// `uint32_t`, so a hash, an HMAC or an HKDF of more is hashed in calls of this many, a
// multiple of SHA-512's 128-byte block. Tests can lower it with `-D` to exercise chunking
// with short inputs.
#ifndef KOVA_CRYPTO_HASH_CHUNK
#define KOVA_CRYPTO_HASH_CHUNK ((size_t)1 << 31)
#endif
_Static_assert(KOVA_CRYPTO_HASH_CHUNK > 0 && KOVA_CRYPTO_HASH_CHUNK % 128 == 0 && KOVA_CRYPTO_HASH_CHUNK <= UINT32_MAX, "a chunk is whole SHA-512 blocks, below 4 GiB");

// Each hash's block functions under one shape, the SHA-2s' (`<name>_blocks`, `<name>_last`):
// `_init(st)`; `_blocks(m, in, st)`, the `m` bytes at `in`, whole blocks; `_last(total, m,
// in, st)`, the last `m` bytes, under a block, of a message of `total` bytes, padded;
// `_finish(st, out)`. MD5's and SHA-1's take blocks by count and the length before the last.
// For each hash, of `words` state words of type `word` and `block` bytes a block:
// - `<name>_rest`: the hash of `prior` bytes, whole blocks in `st` already, then the `n` at
//   `in`, into `out`: the blocks in calls of at most `KOVA_CRYPTO_HASH_CHUNK` bytes, then
//   the last, padded, as `Hacl_Hash_<name>_hash` does in one call;
// - `kova_crypto_<name>`: the hash of `in`, its state wiped after: the state is the hash,
//   and HMAC's and HKDF's hash of a long key is the key HMAC uses.
#define HASH(name, word, words, block)                                                                  \
    static void name##_rest(word *st, uint64_t prior, const uint8_t *in, size_t n, uint8_t *out) {      \
        size_t whole = n - n % (block);                                                                 \
        for (uint64_t at = 0; at < whole; at += KOVA_CRYPTO_HASH_CHUNK) { /* `size_t` may be 32 bits */    \
            size_t m = whole - at < KOVA_CRYPTO_HASH_CHUNK ? whole - at : KOVA_CRYPTO_HASH_CHUNK;       \
            name##_blocks((uint32_t)m, (uint8_t *)in + at, st);                                         \
        }                                                                                               \
        name##_last(prior + (uint64_t)n, (uint32_t)(n % (block)), (uint8_t *)in + whole, st);           \
        name##_finish(st, out);                                                                         \
    }                                                                                                   \
                                                                                                        \
    void kova_crypto_##name(const uint8_t *in, size_t n, uint8_t *out) {                                \
        word st[words];                                                                                 \
        name##_init(st);                                                                                \
        name##_rest(st, 0, in, n, out);                                                                 \
        Lib_Memzero0_memzero0(st, sizeof st);                                                           \
    }

// `kova_crypto_hmac_<name>`: RFC 2104's HMAC of a hash `HASH` made, of `digest` bytes, as
// `Hacl_HMAC_compute_<name>` builds it on the same block functions, but in calls below the
// 4 GiB one takes, its pads and state wiped after.
#define HMAC(name, word, words, block, digest)                                                          \
    void kova_crypto_hmac_##name(const uint8_t *key, size_t key_n, const uint8_t *in, size_t n, uint8_t *out) { \
        uint8_t k[block] = {0};                                                                         \
        if (key_n > (block)) kova_crypto_##name(key, key_n, k);                                         \
        else if (key_n > 0) memcpy(k, key, key_n);                                                      \
        uint8_t inner[block];                                                                           \
        uint8_t outer[(block) + (digest)];                                                              \
        for (size_t i = 0; i < (block); i++) {                                                          \
            inner[i] = k[i] ^ 0x36U;                                                                    \
            outer[i] = k[i] ^ 0x5cU;                                                                    \
        }                                                                                               \
        word st[words];                                                                                 \
        name##_init(st);                                                                                \
        name##_blocks(block, inner, st);                                                                \
        name##_rest(st, block, in, n, outer + (block));                                                 \
        name##_init(st);                                                                                \
        name##_rest(st, 0, outer, sizeof outer, out);                                                   \
        Lib_Memzero0_memzero0(k, sizeof k);                                                             \
        Lib_Memzero0_memzero0(inner, sizeof inner);                                                     \
        Lib_Memzero0_memzero0(outer, sizeof outer);                                                     \
        Lib_Memzero0_memzero0(st, sizeof st);                                                           \
    }

// Each HACL* streaming descriptor borrows this call's inline state and tail.
// The Kova value keeps only the arrays and total length: copies need no fixup.
#define STREAM(name, word, state, update, digest)                                                        \
    void kova_crypto_##name##_init(word *words) {                                                       \
        name##_init(words);                                                                             \
    }                                                                                                   \
                                                                                                        \
    uint64_t kova_crypto_##name##_update(word *words, uint8_t *tail, uint64_t total,                       \
                                        const uint8_t *in, size_t n) {                                 \
        if (n > (UINT64_MAX >> 3) - total) return UINT64_MAX;                                             \
        state h = { .block_state = words, .buf = tail, .total_len = total };                             \
        while (n != 0) {                                                                                \
            uint32_t m = n < KOVA_CRYPTO_HASH_CHUNK ? (uint32_t)n : KOVA_CRYPTO_HASH_CHUNK;               \
            if (update(&h, (uint8_t *)in, m) != Hacl_Streaming_Types_Success) return UINT64_MAX;         \
            in += m;                                                                                    \
            n -= m;                                                                                     \
        }                                                                                               \
        return h.total_len;                                                                             \
    }                                                                                                   \
                                                                                                        \
    void kova_crypto_##name##_digest(const word *words, const uint8_t *tail, uint64_t total,             \
                                     uint8_t *out) {                                                    \
        /* HACL* reads the tail and finalizes a copy of the chaining words. */                          \
        state h = { .block_state = (word *)words, .buf = (uint8_t *)tail, .total_len = total };           \
        digest(&h, out);                                                                                \
    }
