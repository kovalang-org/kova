#include "c.h"
#include "hacl/internal/Hacl_Hash_SHA2.h"

#include "cpu.h"
#include "hash.h"

// The baseline of x86-64, and of Linux's ARMv8, lacks the instructions, so only the vendored function
// is compiled for them. Its headers, included first, are not. GCC 12's `arm_neon.h` puts the intrinsics
// under `crypto`, AES's and SHA-2's together, and inlines them only into a function that has both.
#if KOVA_CRYPTO_SHA256_X86
#include <x86intrin.h>
#if defined(__clang__)
#pragma clang attribute push(__attribute__((target("sha,ssse3,sse4.1"))), apply_to = function)
#else
#pragma GCC push_options
#pragma GCC target("sha,ssse3,sse4.1")
#endif
#include "sha-intrinsics/sha256-x86.c"
#define sha256_process sha256_process_x86
#elif KOVA_CRYPTO_SHA256_ARM
#include <arm_acle.h>
#include <arm_neon.h>
#if defined(__clang__)
#pragma clang attribute push(__attribute__((target("sha2"))), apply_to = function)
#else
#pragma GCC push_options
#pragma GCC target("+crypto")
#endif
#include "sha-intrinsics/sha256-arm.c"
#define sha256_process sha256_process_arm
#endif
#if KOVA_CRYPTO_SHA256_CPU
#if defined(__clang__)
#pragma clang attribute pop
#else
#pragma GCC pop_options
#endif
#endif

#define sha256_init Hacl_Hash_SHA2_sha256_init
#define sha256_finish Hacl_Hash_SHA2_sha256_finish

// The `n` bytes at `in`, whole blocks, in the CPU's SHA-256 instructions where it has them.
static void sha256_blocks(uint32_t n, uint8_t *in, uint32_t *st) {
#if KOVA_CRYPTO_SHA256_CPU
    if (kova__crypto_sha256_cpu()) {
        sha256_process(st, in, n);
        return;
    }
#endif
    Hacl_Hash_SHA2_sha256_update_nblocks(n, in, st);
}

// The last `n` bytes at `in`, at most a block, of a message of `total`, padded as FIPS 180-4 says (5.1.1). HACL*'s
// own always hashes these in C, which is most of what a short message costs.
static void sha256_last(uint64_t total, uint32_t n, const uint8_t *in, uint32_t *st) {
    uint8_t end[128] = {0};
    uint32_t size = n < 56 ? 64 : 128;
    memcpy(end, in, n);
    end[n] = 0x80;
    store64_be(end + size - 8, total * 8);
    sha256_blocks(size, end, st);
}

HASH(sha256, uint32_t, 8, 64)
HMAC(sha256, uint32_t, 8, 64, 32)

static Hacl_Streaming_Types_error_code sha256_stream_update(Hacl_Streaming_MD_state_32 *h, uint8_t *in, uint32_t n) {
#if KOVA_CRYPTO_SHA256_CPU
    if (kova__crypto_sha256_cpu()) {
        // Like HACL*, keep the last block even when full. STREAM has checked
        // the total and supplies a nonempty chunk.
        uint32_t used = h->total_len == 0 ? 0 : 1 + (h->total_len - 1) % 64;
        h->total_len += n;
        if (used && n > 64 - used) {
            memcpy(h->buf + used, in, 64 - used);
            sha256_blocks(64, h->buf, h->block_state);
            in += 64 - used;
            n -= 64 - used;
            used = 0;
        }
        uint32_t whole = (n - 1) / 64 * 64;
        if (whole) {
            sha256_blocks(whole, in, h->block_state);
            in += whole;
            n -= whole;
        }
        memcpy(h->buf + used, in, n);
        return Hacl_Streaming_Types_Success;
    }
#endif
    return Hacl_Hash_SHA2_update_256(h, in, n);
}

static void sha256_stream_digest(Hacl_Streaming_MD_state_32 *h, uint8_t *out) {
    uint32_t st[8];
    memcpy(st, h->block_state, sizeof st);
    sha256_last(h->total_len, h->total_len == 0 ? 0 : 1 + (h->total_len - 1) % 64, h->buf, st);
    sha256_finish(st, out);
}

STREAM(sha256, uint32_t, Hacl_Streaming_MD_state_32, sha256_stream_update, sha256_stream_digest)
