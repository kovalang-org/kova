#include "c.h"
#include "hacl/Hacl_Curve25519_51.h"

int32_t kova_crypto_x25519_public(const uint8_t *private_key, uint8_t *out) {
    Hacl_Curve25519_51_secret_to_public(out, (uint8_t *)private_key);
    return 0;
}

int32_t kova_crypto_x25519(const uint8_t *private_key, const uint8_t *public_key, uint8_t *out) {
    return Hacl_Curve25519_51_ecdh(out, (uint8_t *)private_key, (uint8_t *)public_key) ? 0 : 1;
}
