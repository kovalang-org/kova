#include "c.h"
#include "hacl/Hacl_AEAD_Chacha20Poly1305.h"

int32_t kova_crypto_chacha20poly1305_seal(const uint8_t *key, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || n > UINT32_MAX) return -1;
    Hacl_AEAD_Chacha20Poly1305_encrypt(out, out + n, (uint8_t *)in, (uint32_t)n, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)key, (uint8_t *)nonce);
    return 0;
}

int32_t kova_crypto_chacha20poly1305_open(const uint8_t *key, const uint8_t *nonce, const uint8_t *aad, size_t aad_n, const uint8_t *in, size_t n, uint8_t *out) {
    if (aad_n > UINT32_MAX || (uint64_t)n > UINT64_C(16) + UINT32_MAX) return -1;
    if (n < 16) return 1;
    uint32_t len = (uint32_t)(n - 16);
    return Hacl_AEAD_Chacha20Poly1305_decrypt(out, (uint8_t *)in, len, (uint8_t *)aad, (uint32_t)aad_n, (uint8_t *)key, (uint8_t *)nonce, (uint8_t *)in + len) == 0 ? 0 : 1;
}
