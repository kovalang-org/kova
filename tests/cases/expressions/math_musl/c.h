#include <stdint.h>
#include <string.h>

// The bits of `x`, as `f64.to_bits(x)` gives them.
static inline uint64_t bits_of(double x) {
    uint64_t u;
    memcpy(&u, &x, sizeof u);
    return u;
}
