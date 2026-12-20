#include "c.h"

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
