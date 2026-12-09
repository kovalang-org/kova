#include "c.h"
#include <string.h>

// Inspect the real address, not an alignment the compiler assumes of its type.
static __attribute__((noinline)) bool aligned(const void *p, uintptr_t alignment) {
    uintptr_t address = (uintptr_t)p;
    __asm__("" : "+r"(address));
    return (address & (alignment - 1)) == 0;
}

bool w32_at(const struct w32 *p, uint64_t n) { return aligned(p, 32) && p->n == n; }
bool w64_at(const struct w64 *p, uint64_t n) { return aligned(p, 64) && p->n == n; }
bool wpage_at(const struct wpage *p, uint64_t n) { return aligned(p, 8192) && p->n == n; }
bool w64_next(const struct w64 *a, const struct w64 *b) { return a + 1 == b; }

static bool zero(const void *p, size_t n) {
    const unsigned char *b = p;
    for (size_t i = 0; i < n; i++) if (b[i]) return false;
    return true;
}
bool w64_zero(const struct w64 *p) { return aligned(p, 64) && zero(p, sizeof *p); }
bool wpage_zero(const struct wpage *p) { return aligned(p, 8192) && zero(p, sizeof *p); }

bool w64_fill(struct w64 *p, uint64_t n, uint8_t tag) {
    if (!aligned(p, 64)) return false;
    p->n = n;
    p->tag = tag;
    return true;
}

struct w64 w_sum(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f,
                 uint64_t s1, struct w32 x, struct w64 y, uint64_t s2) {
    struct w64 r;
    memset(&r, 0, sizeof r);
    if (aligned(&x, 32) && aligned(&y, 64))
        r.n = a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * s1 + x.n + y.n + s2 + x.tag + y.tag;
    return r;
}

struct wpage wpage_next(struct wpage p) {
    struct wpage r;
    memset(&r, 0, sizeof r);
    r.n = aligned(&p, 8192) ? p.n + 1 : 0;
    return r;
}

void bump(uint8_t *b) { *b += 1; }
