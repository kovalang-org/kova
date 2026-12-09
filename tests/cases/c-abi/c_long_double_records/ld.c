#include "c.h"

// Past a double's 53 bits where a `long double` is wider: a record that lost its low
// bytes compares unequal. Where it is a `double`, adding it changes nothing.
#define FINE 0x1p-60L

struct ld_hfa ld_mix(struct ld_one one, struct ld_hfa hfa, struct ld_mixed mixed, double tail) {
    // Each argument's low bytes taken off, then the result's last item's put back.
    return (struct ld_hfa){(one.x - FINE) + hfa.a, hfa.b * mixed.f, {hfa.c[0] + (mixed.x - FINE), hfa.c[1] + tail}};
}

ld_fn ld_get(void) { return ld_mix; }

bool ld_drive(ld_fn f) {
    struct ld_hfa r = f(ld_one_of(0.5), ld_hfa_of(1.5, 2.0, 3.0, 4.0), ld_mixed_of(3.0f, 0.25), 7.0);
    return ld_hfa_check(r, 2.0, 6.0, 3.25, 11.0);
}

// Every argument register written, as any C call may.
void ld_scramble(void) {
#if defined(__aarch64__)
    __asm__ volatile("movi v0.16b, #0xa5\n movi v1.16b, #0xa5\n movi v2.16b, #0xa5\n movi v3.16b, #0xa5\n"
                     "movi v4.16b, #0xa5\n movi v5.16b, #0xa5\n movi v6.16b, #0xa5\n movi v7.16b, #0xa5\n"
                     "mov x0, #0xa5\n mov x1, #0xa5\n mov x2, #0xa5\n mov x3, #0xa5"
                     ::: "v0", "v1", "v2", "v3", "v4", "v5", "v6", "v7", "x0", "x1", "x2", "x3");
#endif
}

struct ld_one ld_one_of(double x) { return (struct ld_one){x + FINE}; }
struct ld_hfa ld_hfa_of(double a, double b, double c, double d) { return (struct ld_hfa){a, b, {c, d + FINE}}; }
struct ld_mixed ld_mixed_of(float f, double x) { return (struct ld_mixed){f, x + FINE}; }

bool ld_one_check(struct ld_one v, double x) { return v.x == x + FINE; }
bool ld_hfa_check(struct ld_hfa v, double a, double b, double c, double d) {
    return v.a == a && v.b == b && v.c[0] == c && v.c[1] == d + FINE;
}
bool ld_mixed_check(struct ld_mixed v, float f, double x) { return v.f == f && v.x == x + FINE; }
