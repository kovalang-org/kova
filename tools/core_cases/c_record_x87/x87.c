#include "c.h"

struct ext ext_make(int32_t whole, int32_t quarters) {
    return (struct ext){ whole + quarters / 4.0L + 0x1p-60L };
}

int32_t ext_check(struct ext v, int32_t whole, int32_t quarters) {
    return v.x == ext_make(whole, quarters).x;
}

struct ext ext_add(struct ext v, int32_t quarters) {
    v.x += quarters / 4.0L;
    return v;
}

struct ext ext_after(int64_t a1, int64_t a2, int64_t a3, int64_t a4, int64_t a5, int64_t a6, int64_t a7,
                     double f1, double f2, double f3, double f4, double f5, double f6, double f7, double f8,
                     double f9, struct ext v, int64_t k) {
    v.x += a1 + 2 * a2 + 3 * a3 + 4 * a4 + 5 * a5 + 6 * a6 + 7 * a7;
    v.x += f1 + 2 * f2 + 3 * f3 + 4 * f4 + 5 * f5 + 6 * f6 + 7 * f7 + 8 * f8 + 9 * f9 + 10 * k;
    return v;
}

union ext_int ext_int_step(union ext_int u) {
    u.n += 3;
    return u;
}

union ext_real ext_real_step(union ext_real u) {
    u.d *= 2;
    return u;
}

struct ext_pair ext_pair_step(struct ext_pair p) {
    p.x += 1;
    p.n -= 5;
    return p;
}

union ext_both ext_both_step(union ext_both u) {
    u.w.lo += 1;
    u.w.hi += 5;
    return u;
}

ext_fn ext_pointer(void) { return ext_add; }

int32_t call_ext(ext_fn f) {
    struct ext r = f(ext_make(2, 1), 6);
    return ext_check(r, 3, 3) ? 0 : 1;
}

int32_t call_ext_int(ext_int_fn f) {
    union ext_int r = f((union ext_int){ .n = 40 });
    return r.n == 47 ? 0 : 1;
}
