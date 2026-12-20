#include "c.h"
#include <string.h>
#include "hacl/Hacl_P256.h"
#include "hacl/lib_memzero0.h"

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

int32_t kova_crypto_p256_valid_point(const uint8_t *point) {
    return Hacl_P256_validate_public_key((uint8_t *)point) ? 0 : 1;
}

// HACL*'s `_sha2`, `_sha384` and `_sha512` verifications are `_without_hash` of the
// message's hash, hashed in one call.
int32_t kova_crypto_p256_verify(const uint8_t *point, const uint8_t *digest, const uint8_t *r, const uint8_t *s) {
    return Hacl_P256_ecdsa_verif_without_hash(32, (uint8_t *)digest, (uint8_t *)point, (uint8_t *)r, (uint8_t *)s) ? 0 : 1;
}
