#include "c.h"
#include "hacl/internal/Hacl_Krmllib.h"
#include "hacl/lib_memzero0.h"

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
