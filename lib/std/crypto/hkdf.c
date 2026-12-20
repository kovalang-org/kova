#include "c.h"
#include "hacl/Hacl_HKDF.h"
#include "hacl/lib_memzero0.h"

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
