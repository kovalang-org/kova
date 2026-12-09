// The package's own C: none of `std`'s `kova_crypto_*`, which `std/crypto/c.h` declares
// for `std::crypto` alone.
#include <stdint.h>

static inline int32_t twice(int32_t x) { return 2 * x; }
