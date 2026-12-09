#include "c.h"

// Inspect the real address, not an alignment the compiler assumes of its type.
static __attribute__((noinline)) bool aligned(const void *p, uintptr_t alignment) {
    uintptr_t address = (uintptr_t)p;
    __asm__("" : "+r"(address));
    return (address & (alignment - 1)) == 0;
}

bool w64_fill(struct w64 *p, uint64_t n) {
    if (!aligned(p, 64)) return false;
    p->n = n;
    return true;
}

bool wpage_fill(struct wpage *p, uint64_t n) {
    if (!aligned(p, 8192)) return false;
    p->n = n;
    return true;
}
