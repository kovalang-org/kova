#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <time.h>

struct __attribute__((aligned(64))) wide64 { uint64_t n; };
// Inspects the real address, not an alignment the compiler assumes of the type.
static inline bool wide_check64(const struct wide64 *value, uint64_t n) {
    uintptr_t address = (uintptr_t)value;
    __asm__("" : "+r"(address));
    return (address & 63) == 0 && value->n == n;
}
