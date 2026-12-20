// The functions `c.h` declares, each a bounds check and one call of HACL*, fiat-crypto or
// mlkem-native, no other logic, but the hashes and HMAC: HACL*'s block functions in
// calls below the 4 GiB one takes, as its own one-shot hash and HMAC call them; and the
// portable AES-GCM: GCM over BearSSL's AES and GHASH, at the end of the file. The
// streaming hashes borrow inline state for HACL*'s update and digest. `std`'s C
// exposes only the `kova_crypto_` entry points for this code; all other symbols are local,
// so a program can link its own copy of HACL* without a symbol collision.
#include "c.h"

#include <pthread.h>
#include <stdbool.h>
#include <string.h>

#include "hacl/config.h"
#include "hacl/EverCrypt_AEAD.h"
#include "hacl/internal/EverCrypt_AEAD.h"
#include "hacl/internal/Vale.h"
#include "hacl/EverCrypt_AutoConfig2.h"
#include "hacl/Hacl_AEAD_Chacha20Poly1305.h"
#include "hacl/Hacl_Curve25519_51.h"
#include "hacl/Hacl_HKDF.h"
#include "hacl/Hacl_Bignum64.h"
#include "hacl/internal/Hacl_Hash_MD5.h"
#include "hacl/internal/Hacl_Hash_SHA1.h"
#include "hacl/internal/Hacl_Hash_SHA2.h"
#include "hacl/internal/Hacl_Streaming_Types.h"
#include "hacl/Hacl_P256.h"
#include "hacl/Hacl_RSAPSS.h"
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
#define md5_init Hacl_Hash_MD5_init
#define md5_blocks(m, in, st) Hacl_Hash_MD5_update_multi(st, in, (uint32_t)(m) / 64)
#define md5_last(total, m, in, st) Hacl_Hash_MD5_update_last(st, (total) - (m), in, m)
#define md5_finish Hacl_Hash_MD5_finish
#define sha1_init Hacl_Hash_SHA1_init
#define sha1_blocks(m, in, st) Hacl_Hash_SHA1_update_multi(st, in, (uint32_t)(m) / 64)
#define sha1_last(total, m, in, st) Hacl_Hash_SHA1_update_last(st, (total) - (m), in, m)
#define sha1_finish Hacl_Hash_SHA1_finish
#define sha256_init Hacl_Hash_SHA2_sha256_init
#define sha256_blocks Hacl_Hash_SHA2_sha256_update_nblocks
#define sha256_last Hacl_Hash_SHA2_sha256_update_last
#define sha256_finish Hacl_Hash_SHA2_sha256_finish
#define sha384_init Hacl_Hash_SHA2_sha384_init
#define sha384_blocks Hacl_Hash_SHA2_sha384_update_nblocks
#define sha384_last(total, m, in, st) Hacl_Hash_SHA2_sha384_update_last(FStar_UInt128_uint64_to_uint128(total), m, in, st)
#define sha384_finish Hacl_Hash_SHA2_sha384_finish
#define sha512_init Hacl_Hash_SHA2_sha512_init
#define sha512_blocks Hacl_Hash_SHA2_sha512_update_nblocks
#define sha512_last(total, m, in, st) Hacl_Hash_SHA2_sha512_update_last(FStar_UInt128_uint64_to_uint128(total), m, in, st)
#define sha512_finish Hacl_Hash_SHA2_sha512_finish

// For each hash, of `words` state words of type `word` and `block` bytes a block:
// - `<name>_rest`: the hash of `prior` bytes, whole blocks in `st` already, then the `n` at
//   `in`, into `out`: the blocks in calls of at most `KOVA_CRYPTO_HASH_CHUNK` bytes, then
//   the last, padded, as `Hacl_Hash_<name>_hash` does in one call;
// - `kova_crypto_<name>`: the hash of `in`, its state wiped after: the state is the hash,
//   and HMAC's and HKDF's hash of a long key is the key HMAC uses.
#define HASH(name, word, words, block)                                                                  \
    static void name##_rest(word *st, uint64_t prior, const uint8_t *in, size_t n, uint8_t *out) {      \
        size_t whole = n - n % (block);                                                                 \
        for (size_t at = 0; at < whole; at += KOVA_CRYPTO_HASH_CHUNK) {                                 \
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

HASH(md5, uint32_t, 4, 64)
HASH(sha1, uint32_t, 5, 64)
HMAC(sha1, uint32_t, 5, 64, 20)
HASH(sha256, uint32_t, 8, 64)
HMAC(sha256, uint32_t, 8, 64, 32)
HASH(sha384, uint64_t, 8, 128)
HMAC(sha384, uint64_t, 8, 128, 48)
HASH(sha512, uint64_t, 8, 128)
HMAC(sha512, uint64_t, 8, 128, 64)

#if HACL_CAN_COMPILE_VALE
#include <cpuid.h>

// SHA-256 and AES-GCM share AutoConfig2's mutable feature table.
// Both need SSE2, SSSE3 and SSE4.1. Only AES-GCM needs AVX and OS support
// for saving its registers. Tests can force either fallback independently.
static pthread_once_t vale_once = PTHREAD_ONCE_INIT;
static bool aes_gcm_cpu;
static bool sha256_cpu;

static void vale_init(void) {
    EverCrypt_AutoConfig2_init();
    // CPUID can return another leaf's bits for an unsupported leaf 7.
    bool sse = EverCrypt_AutoConfig2_has_sse();
    sha256_cpu = __get_cpuid_max(0, NULL) >= 7 && sse && EverCrypt_AutoConfig2_has_shaext();
#ifdef KOVA_CRYPTO_SHA256_PORTABLE
    sha256_cpu = false;
#endif
    aes_gcm_cpu = sse && EverCrypt_AutoConfig2_has_aesni() && EverCrypt_AutoConfig2_has_pclmulqdq()
        && EverCrypt_AutoConfig2_has_avx() && EverCrypt_AutoConfig2_has_movbe();
#ifdef KOVA_CRYPTO_AES_PORTABLE
    aes_gcm_cpu = false;
#endif
}
#endif

static Hacl_Streaming_Types_error_code sha256_stream_update(Hacl_Streaming_MD_state_32 *h, uint8_t *in, uint32_t n) {
#if HACL_CAN_COMPILE_VALE
    pthread_once(&vale_once, vale_init);
    if (sha256_cpu) {
        // Like HACL*, keep the last block even when full. STREAM has checked
        // the total and supplies a nonempty chunk. Vale takes blocks, not bytes.
        uint32_t used = h->total_len == 0 ? 0 : 1 + (h->total_len - 1) % 64;
        h->total_len += n;
        if (used && n > 64 - used) {
            memcpy(h->buf + used, in, 64 - used);
            sha256_update(h->block_state, h->buf, 1, (uint32_t *)Hacl_Hash_SHA2_k224_256);
            in += 64 - used;
            n -= 64 - used;
            used = 0;
        }
        uint32_t blocks = (n - 1) / 64;
        if (blocks) {
            sha256_update(h->block_state, in, blocks, (uint32_t *)Hacl_Hash_SHA2_k224_256);
            in += blocks * 64;
            n -= blocks * 64;
        }
        memcpy(h->buf + used, in, n);
        return Hacl_Streaming_Types_Success;
    }
#endif
    return Hacl_Hash_SHA2_update_256(h, in, n);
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

STREAM(md5, uint32_t, Hacl_Streaming_MD_state_32, Hacl_Hash_MD5_update, Hacl_Hash_MD5_digest)
STREAM(sha1, uint32_t, Hacl_Streaming_MD_state_32, Hacl_Hash_SHA1_update, Hacl_Hash_SHA1_digest)
STREAM(sha256, uint32_t, Hacl_Streaming_MD_state_32, sha256_stream_update, Hacl_Hash_SHA2_digest_256)
STREAM(sha384, uint64_t, Hacl_Streaming_MD_state_64, Hacl_Hash_SHA2_update_384, Hacl_Hash_SHA2_digest_384)
STREAM(sha512, uint64_t, Hacl_Streaming_MD_state_64, Hacl_Hash_SHA2_update_512, Hacl_Hash_SHA2_digest_512)

// HACL*'s expand builds the hash's output, `info` and a counter byte in one block on the
// stack, a variable-length array: `info` is bounded so that the block fits on any stack. A
// key longer than a block is its hash in HMAC (RFC 2104, 2): it is hashed here, where its
// length can pass `uint32_t`.
#define HKDF_INFO_MAX 65536

#define HKDF_EXPAND(bits, block, digest)                                                                \
    int32_t kova_crypto_hkdf_expand_sha##bits(const uint8_t *prk, size_t prk_n, const uint8_t *info, size_t info_n, uint8_t *out, size_t n) { \
        if (info_n > HKDF_INFO_MAX || n > 255 * (digest)) return -1;                                    \
        uint8_t key[digest] = {0};                                                                      \
        if (prk_n > (block)) {                                                                          \
            kova_crypto_sha##bits(prk, prk_n, key);                                                     \
            prk = key;                                                                                  \
            prk_n = sizeof key;                                                                         \
        }                                                                                               \
        Hacl_HKDF_expand_sha2_##bits(out, (uint8_t *)prk, (uint32_t)prk_n, (uint8_t *)info, (uint32_t)info_n, (uint32_t)n); \
        Lib_Memzero0_memzero0(key, sizeof key);                                                         \
        return 0;                                                                                       \
    }

HKDF_EXPAND(256, 64, 32)
HKDF_EXPAND(384, 128, 48)
HKDF_EXPAND(512, 128, 64)

int32_t kova_crypto_chacha20poly1305_seal(const uint8_t *key, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > UINT32_MAX) return -1;
    Hacl_AEAD_Chacha20Poly1305_encrypt(out, out + n, (uint8_t *)in, (uint32_t)n, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)key, (uint8_t *)nonce);
    return 0;
}

int32_t kova_crypto_chacha20poly1305_open(const uint8_t *key, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > (size_t)UINT32_MAX + 16) return -1;
    if (n < 16) return 1;
    uint32_t len = (uint32_t)(n - 16);
    return Hacl_AEAD_Chacha20Poly1305_decrypt(out, (uint8_t *)in, len, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)key, (uint8_t *)nonce, (uint8_t *)in + len) == 0 ? 0 : 1;
}

// AES-GCM: Vale's verified assembly where `hacl/config.h` builds it, x86-64 Linux, on a CPU
// with its instructions; else BearSSL's portable constant-time C, at the end of this file: on
// every other target, and on an x86-64 Linux CPU without them, as a VM's default CPU type
// often is. The two expand a key to different bytes, so which one runs is decided once a
// process, by `aes_gcm_vale`, and every expand, seal and open asks it: a key is always read
// by the code that expanded it.
static void portable_aes_gcm_expand(const uint8_t *key, size_t key_n, uint8_t *out);
static int32_t portable_aes_gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out);
static int32_t portable_aes_gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out);

#if HACL_CAN_COMPILE_VALE
static bool aes_gcm_vale(void) {
    pthread_once(&vale_once, vale_init);
    return aes_gcm_cpu;
}

// EverCrypt's status, as `c.h` gives it: `AuthenticationFailure` where a tag differs; its
// `UnsupportedAlgorithm`, where the CPU lacks an instruction, `aes_gcm_vale` rules out.
static int32_t aes_gcm_status(EverCrypt_Error_error_code e) {
    if (e == EverCrypt_Error_Success) return 0;
    if (e == EverCrypt_Error_AuthenticationFailure) return 1;
    return -2;
}

// Vale's key expansion, as `EverCrypt_AEAD_create_in` makes it, but into Kova's bytes
// rather than a `malloc`'d state: the round keys, then GHASH's powers of the hash key.
void kova_crypto_aes128gcm_expand(const uint8_t *key, uint8_t *out) {
    if (!aes_gcm_vale()) {
        portable_aes_gcm_expand(key, 16, out);
        return;
    }
    aes128_key_expansion((uint8_t *)key, out);
    aes128_keyhash_init(out, out + 176);
}

void kova_crypto_aes256gcm_expand(const uint8_t *key, uint8_t *out) {
    if (!aes_gcm_vale()) {
        portable_aes_gcm_expand(key, 32, out);
        return;
    }
    aes256_key_expansion((uint8_t *)key, out);
    aes256_keyhash_init(out, out + 240);
}

// EverCrypt's state of an expanded key, on the stack: the key, then the scratch room Vale
// writes after it (`EverCrypt_AEAD_create_in`'s 480 and 544 bytes), which is why the
// expanded key is copied rather than borrowed. Wiped after the call, scratch and key alike.
#define AES128_STATE 480
#define AES256_STATE 544

int32_t kova_crypto_aes128gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > UINT32_MAX) return -1;
    if (!aes_gcm_vale()) return portable_aes_gcm_seal(expanded, nonce, aad, aad_n, in, n, out);
    uint8_t ek[AES128_STATE] = { 0 };
    memcpy(ek, expanded, KOVA_CRYPTO_AES128GCM_EXPANDED);
    EverCrypt_AEAD_state_s s = { .impl = Spec_Cipher_Expansion_Vale_AES128, .ek = ek };
    EverCrypt_Error_error_code e = EverCrypt_AEAD_encrypt(&s, (uint8_t *)nonce, 12, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)in, (uint32_t)n, out, out + n);
    Lib_Memzero0_memzero0(ek, sizeof ek);
    return aes_gcm_status(e);
}

int32_t kova_crypto_aes128gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > (size_t)UINT32_MAX + 16) return -1;
    if (n < 16) return 1;
    if (!aes_gcm_vale()) return portable_aes_gcm_open(expanded, nonce, aad, aad_n, in, n, out);
    uint32_t len = (uint32_t)(n - 16);
    uint8_t ek[AES128_STATE] = { 0 };
    memcpy(ek, expanded, KOVA_CRYPTO_AES128GCM_EXPANDED);
    EverCrypt_AEAD_state_s s = { .impl = Spec_Cipher_Expansion_Vale_AES128, .ek = ek };
    EverCrypt_Error_error_code e = EverCrypt_AEAD_decrypt(&s, (uint8_t *)nonce, 12, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)in, len, (uint8_t *)in + len, out);
    Lib_Memzero0_memzero0(ek, sizeof ek);
    if (e == EverCrypt_Error_AuthenticationFailure) Lib_Memzero0_memzero0(out, len);
    return aes_gcm_status(e);
}

int32_t kova_crypto_aes256gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > UINT32_MAX) return -1;
    if (!aes_gcm_vale()) return portable_aes_gcm_seal(expanded, nonce, aad, aad_n, in, n, out);
    uint8_t ek[AES256_STATE] = { 0 };
    memcpy(ek, expanded, KOVA_CRYPTO_AES256GCM_EXPANDED);
    EverCrypt_AEAD_state_s s = { .impl = Spec_Cipher_Expansion_Vale_AES256, .ek = ek };
    EverCrypt_Error_error_code e = EverCrypt_AEAD_encrypt(&s, (uint8_t *)nonce, 12, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)in, (uint32_t)n, out, out + n);
    Lib_Memzero0_memzero0(ek, sizeof ek);
    return aes_gcm_status(e);
}

int32_t kova_crypto_aes256gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > (size_t)UINT32_MAX + 16) return -1;
    if (n < 16) return 1;
    if (!aes_gcm_vale()) return portable_aes_gcm_open(expanded, nonce, aad, aad_n, in, n, out);
    uint32_t len = (uint32_t)(n - 16);
    uint8_t ek[AES256_STATE] = { 0 };
    memcpy(ek, expanded, KOVA_CRYPTO_AES256GCM_EXPANDED);
    EverCrypt_AEAD_state_s s = { .impl = Spec_Cipher_Expansion_Vale_AES256, .ek = ek };
    EverCrypt_Error_error_code e = EverCrypt_AEAD_decrypt(&s, (uint8_t *)nonce, 12, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)in, len, (uint8_t *)in + len, out);
    Lib_Memzero0_memzero0(ek, sizeof ek);
    if (e == EverCrypt_Error_AuthenticationFailure) Lib_Memzero0_memzero0(out, len);
    return aes_gcm_status(e);
}
#endif

int32_t kova_crypto_x25519_public(const uint8_t *private_key, uint8_t *out) {
    Hacl_Curve25519_51_secret_to_public(out, (uint8_t *)private_key);
    return 0;
}

int32_t kova_crypto_x25519(const uint8_t *private_key, const uint8_t *public_key, uint8_t *out) {
    return Hacl_Curve25519_51_ecdh(out, (uint8_t *)private_key, (uint8_t *)public_key) ? 0 : 1;
}

// HACL*'s P-256 ECDH checks the scalar's range and the peer's point itself, and writes the
// product's x and y; `out` takes the x whatever the outcome, so no branch is taken here.
int32_t kova_crypto_p256_public(const uint8_t *private_key, uint8_t *out) {
    return Hacl_P256_dh_initiator(out, (uint8_t *)private_key) ? 0 : 1;
}

int32_t kova_crypto_p256_ecdh(const uint8_t *private_key, const uint8_t *point, uint8_t *out) {
    uint8_t product[64] = {0};
    bool ok = Hacl_P256_dh_responder(product, (uint8_t *)point, (uint8_t *)private_key);
    memcpy(out, product, 32);
    Lib_Memzero0_memzero0(product, 64);
    return ok ? 0 : 1;
}

// The portable ML-KEM-768 build exposes deterministic key generation and decapsulation.
// The caller supplies the seed. Implementation functions are `static` except for SHA-3 and
// Keccak symbols, which take the module's own prefix, `kova__crypto_`, as the names
// `crypto_names.h` renames do.
#define MLK_CONFIG_FILE "mlkem/mlkem_native_config.h"
#define MLK_CONFIG_PARAMETER_SET 768
#define MLK_CONFIG_NAMESPACE_PREFIX kova__crypto_mlkem
#define MLK_CONFIG_NO_RANDOMIZED_API
#define MLK_CONFIG_NO_ENCAPS_API
#define MLK_CONFIG_INTERNAL_API_QUALIFIER static
#define MLK_CONFIG_EXTERNAL_API_QUALIFIER static
#include "mlkem/mlkem_native.c"

int32_t kova_crypto_mlkem768_keys(const uint8_t *seed, uint8_t *public_key, uint8_t *private_key) {
    return kova__crypto_mlkem_keypair_derand(public_key, private_key, seed) == 0 ? 0 : 1;
}

int32_t kova_crypto_mlkem768_decapsulate(const uint8_t *private_key, const uint8_t *ciphertext, uint8_t *out) {
    return kova__crypto_mlkem_dec(out, ciphertext, private_key) == 0 ? 0 : 1;
}

// Signatures. HACL*'s P-256 checks the point and the range of `r` and `s` itself; its RSA
// sizes arrays on the stack from the modulus's bits before it checks anything, so the bits
// are bounded here, and a key's bytes match its bits, which is all HACL* reads of them.

int32_t kova_crypto_p256_valid_point(const uint8_t *point) {
    return Hacl_P256_validate_public_key((uint8_t *)point) ? 0 : 1;
}

// HACL*'s `_sha2`, `_sha384` and `_sha512` verifications are `_without_hash` of the
// message's hash, hashed in one call.
int32_t kova_crypto_p256_verify(const uint8_t *point, const uint8_t *digest, const uint8_t *r, const uint8_t *s) {
    return Hacl_P256_ecdsa_verif_without_hash(32, (uint8_t *)digest, (uint8_t *)point, (uint8_t *)r, (uint8_t *)s) ? 0 : 1;
}

// A modulus of 2,048 to 8,192 bits, as 64-bit limbs.
#define RSA_LIMBS_MIN 32
#define RSA_LIMBS_MAX 128

int32_t kova_crypto_rsa_power(const uint64_t *n, const uint64_t *base, size_t len, uint64_t e, size_t e_bits, uint64_t *out) {
    if (len < RSA_LIMBS_MIN || len > RSA_LIMBS_MAX || e_bits == 0 || e_bits > 64) return -1;
    if (n[len - 1] == 0 || (len == RSA_LIMBS_MIN && (n[len - 1] >> 63) == 0)) return -1;
    return Hacl_Bignum64_mod_exp_vartime((uint32_t)len, (uint64_t *)n, (uint64_t *)base, (uint32_t)e_bits, &e, out) ? 0 : 1;
}

// The bounds of `kova_crypto_rsa_pss_verify_*`'s arguments, `c.h` says which.
static int rsa_pss_bounded(size_t n_n, size_t n_bits, size_t e_n, size_t e_bits, size_t salt, size_t msg_n, size_t sig_n) {
    return n_bits >= 2048 && n_bits <= 8192 && n_n == (n_bits + 7) / 8 && e_bits > 0 && e_bits <= 64 && e_n == (e_bits + 7) / 8 && salt <= UINT32_MAX && msg_n <= UINT32_MAX && sig_n <= UINT32_MAX;
}

int32_t kova_crypto_rsa_pss_verify_sha256(const uint8_t *n, size_t n_n, size_t n_bits, const uint8_t *e, size_t e_n, size_t e_bits, size_t salt, const uint8_t *msg, size_t msg_n, const uint8_t *sig, size_t sig_n) {
    if (!rsa_pss_bounded(n_n, n_bits, e_n, e_bits, salt, msg_n, sig_n)) return -1;
    return Hacl_RSAPSS_rsapss_pkey_verify(Spec_Hash_Definitions_SHA2_256, (uint32_t)n_bits, (uint32_t)e_bits, (uint8_t *)n, (uint8_t *)e, (uint32_t)salt, (uint32_t)sig_n, (uint8_t *)sig, (uint32_t)msg_n, (uint8_t *)msg) ? 0 : 1;
}

int32_t kova_crypto_rsa_pss_verify_sha384(const uint8_t *n, size_t n_n, size_t n_bits, const uint8_t *e, size_t e_n, size_t e_bits, size_t salt, const uint8_t *msg, size_t msg_n, const uint8_t *sig, size_t sig_n) {
    if (!rsa_pss_bounded(n_n, n_bits, e_n, e_bits, salt, msg_n, sig_n)) return -1;
    return Hacl_RSAPSS_rsapss_pkey_verify(Spec_Hash_Definitions_SHA2_384, (uint32_t)n_bits, (uint32_t)e_bits, (uint8_t *)n, (uint8_t *)e, (uint32_t)salt, (uint32_t)sig_n, (uint8_t *)sig, (uint32_t)msg_n, (uint8_t *)msg) ? 0 : 1;
}

int32_t kova_crypto_rsa_pss_verify_sha512(const uint8_t *n, size_t n_n, size_t n_bits, const uint8_t *e, size_t e_n, size_t e_bits, size_t salt, const uint8_t *msg, size_t msg_n, const uint8_t *sig, size_t sig_n) {
    if (!rsa_pss_bounded(n_n, n_bits, e_n, e_bits, salt, msg_n, sig_n)) return -1;
    return Hacl_RSAPSS_rsapss_pkey_verify(Spec_Hash_Definitions_SHA2_512, (uint32_t)n_bits, (uint32_t)e_bits, (uint8_t *)n, (uint8_t *)e, (uint32_t)salt, (uint32_t)sig_n, (uint8_t *)sig, (uint32_t)msg_n, (uint8_t *)msg) ? 0 : 1;
}

// P-384, fiat-crypto's: each function one call of fiat's, `*_to_montgomery` after the bound
// fiat's functions assume and don't check, which its `msat` gives (the modulus, a seventh
// limb of 0 above it). fiat's functions are `static`: their files are included here.
#include "fiat/p384_64.c"
#include "fiat/p384_scalar_64.c"

// Whether `a`, six limbs, is below `m`, the first six of `msat`'s seven.
static int p384_below(const uint64_t *a, const uint64_t *m) {
    for (int i = 5; i >= 0; i--) {
        if (a[i] != m[i]) return a[i] < m[i];
    }
    return 0;
}

int32_t kova_crypto_p384_to_montgomery(const uint64_t *a, uint64_t *out) {
    uint64_t m[7];
    fiat_p384_msat(m);
    if (!p384_below(a, m)) return 1;
    fiat_p384_to_montgomery(out, a);
    return 0;
}

void kova_crypto_p384_from_montgomery(const uint64_t *a, uint64_t *out) {
    fiat_p384_from_montgomery(out, a);
}

void kova_crypto_p384_mul(const uint64_t *a, const uint64_t *b, uint64_t *out) {
    fiat_p384_mul(out, a, b);
}

void kova_crypto_p384_square(const uint64_t *a, uint64_t *out) {
    fiat_p384_square(out, a);
}

void kova_crypto_p384_add(const uint64_t *a, const uint64_t *b, uint64_t *out) {
    fiat_p384_add(out, a, b);
}

void kova_crypto_p384_sub(const uint64_t *a, const uint64_t *b, uint64_t *out) {
    fiat_p384_sub(out, a, b);
}

int32_t kova_crypto_p384_scalar_to_montgomery(const uint64_t *a, uint64_t *out) {
    uint64_t m[7];
    fiat_p384_scalar_msat(m);
    if (!p384_below(a, m)) return 1;
    fiat_p384_scalar_to_montgomery(out, a);
    return 0;
}

void kova_crypto_p384_scalar_from_montgomery(const uint64_t *a, uint64_t *out) {
    fiat_p384_scalar_from_montgomery(out, a);
}

void kova_crypto_p384_scalar_mul(const uint64_t *a, const uint64_t *b, uint64_t *out) {
    fiat_p384_scalar_mul(out, a, b);
}

void kova_crypto_p384_scalar_square(const uint64_t *a, uint64_t *out) {
    fiat_p384_scalar_square(out, a);
}

// HACL*'s own mask, as its tag and point comparisons build it: all ones where two bytes are
// equal, with no branch.
int32_t kova_crypto_equal(const uint8_t *a, const uint8_t *b, size_t n) {
    uint8_t all = 255U;
    for (size_t i = 0; i < n; i++) all &= FStar_UInt8_eq_mask(a[i], b[i]);
    return all == 255U;
}

void kova_crypto_wipe(uint8_t *p, size_t n) {
    Lib_Memzero0_memzero0(p, n);
}

// AES-GCM where Vale doesn't run it: BearSSL's constant-time C, which neither looks up a table
// by a secret nor branches on one: AES bitsliced over 64-bit words (`aes_ct64`) in counter mode,
// and GHASH by integer multiplications whose carries can't reach the bits kept
// (`ghash_ctmul64`). GCM over the two is here (NIST SP 800-38D, a 96-bit nonce), each called
// directly: BearSSL's own GCM calls the cipher through a table of functions cast to another
// type, which `--sanitize` stops at. Its functions are global, renamed by `crypto_names.h` as
// HACL*'s are. Last in the file: `inner.h`'s macros (`MUL`, `GE`, …) reach no code after it.
// Bytes are read and written one at a time on every target: on x86, `inner.h` would read a
// word through a pointer that may not be aligned (a key or nonce at any address), undefined
// behaviour that `--sanitize` stops at.
#define BR_LE_UNALIGNED 0
#define BR_BE_UNALIGNED 0
#include "bearssl/aes_ct64.c"
#include "bearssl/aes_ct64_enc.c"
#include "bearssl/aes_ct64_ctr.c"
#include "bearssl/ghash_ctmul64.c"
#include "bearssl/dec32le.c"
#include "bearssl/enc32le.c"

// The expanded key is aes_ct64's context in counter mode, as `br_aes_ct64_ctr_init` writes
// it, copied whole: its fields are BearSSL's to read, not ours.
_Static_assert(sizeof(br_aes_ct64_ctr_keys) <= KOVA_CRYPTO_AES128GCM_EXPANDED, "aes_ct64's context fits an expanded AES-128-GCM key");

static void portable_aes_gcm_expand(const uint8_t *key, size_t key_n, uint8_t *out) {
    br_aes_ct64_ctr_keys keys;
    br_aes_ct64_ctr_init(&keys, key, key_n);
    memcpy(out, &keys, sizeof keys);
    Lib_Memzero0_memzero0(&keys, sizeof keys);
}

// GCM's tag of `aad` and the ciphertext `c`, `c_n` bytes, under the context `keys` and
// `nonce`, into `tag`: GHASH under the hash key, the encrypted zero block (counter 0 of a
// zero nonce), of each, zero-padded, then of their lengths in bits, XORed with the first
// counter block's keystream (counter 1). The hash key and GHASH's state are wiped after.
static void aes_gcm_tag(const br_aes_ct64_ctr_keys *keys, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *c, size_t c_n, uint8_t *tag) {
    uint8_t h[16] = {0};
    uint8_t zero_nonce[12] = {0};
    br_aes_ct64_ctr_run(keys, zero_nonce, 0, h, sizeof h);
    uint8_t y[16] = {0};
    uint8_t lengths[16];
    br_enc64be(lengths, (uint64_t)aad_n << 3);
    br_enc64be(lengths + 8, (uint64_t)c_n << 3);
    br_ghash_ctmul64(y, h, aad, aad_n);
    br_ghash_ctmul64(y, h, c, c_n);
    br_ghash_ctmul64(y, h, lengths, sizeof lengths);
    memset(tag, 0, 16);
    br_aes_ct64_ctr_run(keys, nonce, 1, tag, 16);
    for (size_t i = 0; i < 16; i++) tag[i] ^= y[i];
    Lib_Memzero0_memzero0(h, sizeof h);
    Lib_Memzero0_memzero0(y, sizeof y);
}

// The context is copied from `expanded` to the stack for the call and wiped there after; the
// stack frames of BearSSL's own functions are not wiped. The message is encrypted in place in
// `out`, from counter 2.
static int32_t portable_aes_gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > UINT32_MAX) return -1;
    br_aes_ct64_ctr_keys keys;
    memcpy(&keys, expanded, sizeof keys);
    if (n > 0) memcpy(out, in, n);
    br_aes_ct64_ctr_run(&keys, nonce, 2, out, n);
    aes_gcm_tag(&keys, nonce, aad, aad_n, out, n, out + n);
    Lib_Memzero0_memzero0(&keys, sizeof keys);
    return 0;
}

// The tag is checked, in constant time, before anything is decrypted: where it differs,
// `out` is only zeroed, as on Vale's path.
static int32_t portable_aes_gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > (size_t)UINT32_MAX + 16) return -1;
    if (n < 16) return 1;
    size_t len = n - 16;
    br_aes_ct64_ctr_keys keys;
    memcpy(&keys, expanded, sizeof keys);
    uint8_t tag[16];
    aes_gcm_tag(&keys, nonce, aad, aad_n, in, len, tag);
    int32_t ok = kova_crypto_equal(tag, in + len, sizeof tag);
    if (ok) {
        if (len > 0) memcpy(out, in, len);
        br_aes_ct64_ctr_run(&keys, nonce, 2, out, len);
    } else {
        Lib_Memzero0_memzero0(out, len);
    }
    Lib_Memzero0_memzero0(tag, sizeof tag);
    Lib_Memzero0_memzero0(&keys, sizeof keys);
    return ok ? 0 : 1;
}

// Off x86-64 Linux, the portable C alone.
#if !HACL_CAN_COMPILE_VALE
void kova_crypto_aes128gcm_expand(const uint8_t *key, uint8_t *out) {
    portable_aes_gcm_expand(key, 16, out);
}

void kova_crypto_aes256gcm_expand(const uint8_t *key, uint8_t *out) {
    portable_aes_gcm_expand(key, 32, out);
}

int32_t kova_crypto_aes128gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    return portable_aes_gcm_seal(expanded, nonce, aad, aad_n, in, n, out);
}

int32_t kova_crypto_aes128gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    return portable_aes_gcm_open(expanded, nonce, aad, aad_n, in, n, out);
}

int32_t kova_crypto_aes256gcm_seal(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    return portable_aes_gcm_seal(expanded, nonce, aad, aad_n, in, n, out);
}

int32_t kova_crypto_aes256gcm_open(const uint8_t *expanded, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    return portable_aes_gcm_open(expanded, nonce, aad, aad_n, in, n, out);
}
#endif
