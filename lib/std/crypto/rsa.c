#include "c.h"
#include "hacl/Hacl_Bignum64.h"
#include "hacl/Hacl_RSAPSS.h"

// HACL* sizes arrays on the stack from the modulus's bits before checking them.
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
