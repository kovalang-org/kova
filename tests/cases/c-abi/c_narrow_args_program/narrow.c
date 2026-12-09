#include "c.h"
#include <stdarg.h>
int32_t widen_i8(int8_t a) { return a; }
int32_t widen_u8(uint8_t a) { return a; }
int32_t widen_i16(int16_t a) { return a; }
int32_t widen_u16(uint16_t a) { return a; }
int64_t stacked(int64_t r0, int64_t r1, int64_t r2, int64_t r3, int64_t r4, int64_t r5, int64_t r6,
                int64_t r7, double f0, double f1, double f2, double f3, double f4, double f5,
                double f6, double f7, int8_t s0, int16_t s1, uint8_t s2, int32_t s3, float s4,
                uint16_t s5, int64_t s6) {
    return r0 + 2 * r1 + 3 * r2 + 4 * r3 + 5 * r4 + 6 * r5 + 7 * r6 + 8 * r7
        + (int64_t)(f0 + 2 * f1 + 3 * f2 + 4 * f3 + 5 * f4 + 6 * f5 + 7 * f6 + 8 * f7)
        + 1000LL * s0 + 100000LL * s1 + 10000000LL * s2 + 1000000000LL * s3 + (int64_t)(s4 * 4)
        + 100000000000LL * s5 + s6 * 1000000000000000LL;
}
double sum_pairs(int n, ...) {
    va_list ap;
    va_start(ap, n);
    double s = 0;
    for (int i = 0; i < n; i++) {
        int k = va_arg(ap, int);
        s += k * va_arg(ap, double);
    }
    va_end(ap);
    return s;
}
int32_t drive_narrow(narrow_fn f) { return f(-7, 200, -300, 60000); }
int32_t drive_result(result_fn f, int32_t x) { return f(x); }
int64_t drive_stacked(stacked_fn f) {
    return f(1, 2, 3, 4, 5, 6, 7, 8, 0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5, 7.5, -3, -2, 250, -1, 2.5f, 65535, 9);
}
