#include "c.h"

// Past a double's 53 bits: a record that lost a `long double`'s low bytes compares unequal.
#define FINE 0x1p-60L

struct quad4 quad_mix(double d, struct quad2 p, float f, struct quad1 one, struct quad4 four, double tail) {
    return (struct quad4){d + p.a + one.x, p.b * f + four.a, four.b + 2 * four.c, four.d + tail};
}

quad_fn quad_get(void) { return quad_mix; }

bool quad_drive(quad_fn f) {
    struct quad4 r = f(0.5, quad2_of(1.5, 2.0), 3.0f, quad1_of(0.25), quad4_of(3.0, 4.0, 5.0, 6.0), 7.0);
    return quad_check(r, 2.25, 9.0, 14.0, 13.0);
}

// Every argument vector register written, as any C call may.
void quad_scramble(void) {
#if defined(__aarch64__)
    __asm__ volatile("movi v0.16b, #0xa5\n movi v1.16b, #0xa5\n movi v2.16b, #0xa5\n movi v3.16b, #0xa5\n"
                     "movi v4.16b, #0xa5\n movi v5.16b, #0xa5\n movi v6.16b, #0xa5\n movi v7.16b, #0xa5"
                     ::: "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7");
#endif
}

struct quad1 quad1_of(double x) { return (struct quad1){x}; }
struct quad2 quad2_of(double a, double b) { return (struct quad2){a + FINE, b}; }
struct quad4 quad4_of(double a, double b, double c, double d) { return (struct quad4){a, b, c, d}; }

bool quad_check(struct quad4 v, double a, double b, double c, double d) {
    return v.a == a + FINE && v.b == b && v.c == c && v.d == d;
}

bool wide_check(const struct wide64 *value, uint64_t n) {
    return ((uintptr_t)value & 63) == 0 && value->n == n;
}
