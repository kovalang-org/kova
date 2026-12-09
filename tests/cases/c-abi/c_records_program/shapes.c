// Each function changes every field, so a lost or misplaced byte shows in the run.
#include "c.h"
#include <stdarg.h>
struct hfa3 hfa3_step(struct hfa3 v) { v.a += 1; v.b *= 2; v.c -= 0.5f; return v; }
struct hfa4d hfa4d_step(struct hfa4d v) { v.a += 1; v.b *= 2; v.c -= 0.5; v.d = v.a + v.d; return v; }
struct mixed mixed_step(struct mixed v) { v.a = v.a * 3 + 1; v.b -= 7; return v; }
struct fi fi_step(struct fi v) { v.d *= 4; v.i += 100; return v; }
struct bytes3 bytes3_step(struct bytes3 v) { v.a += 1; v.b += 2; v.c += 3; return v; }
struct big big_step(struct big v) { v.a += 1; v.b += 2; v.c += 3; v.d += 4; v.e += 5; return v; }
struct hfa2f hfa2f_step(struct hfa2f v) { float t = v.a; v.a = v.b; v.b = t; return v; }
double spill(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g,
             struct mixed m, double x0, double x1, double x2, double x3, double x4, double x5,
             double x6, struct hfa3 h, struct bytes3 t, struct big big, float last, int8_t small) {
    return a + 2*b + 3*c + 4*d + 5*e + 6*f + 7*g + 10*m.a + 100*m.b + x0 + 2*x1 + 3*x2 + 4*x3 + 5*x4 + 6*x5 + 7*x6
        + 1000*h.a + 2000*h.b + 3000*h.c + t.a + 10*t.b + 100*t.c + big.a + big.b + big.c + big.d + big.e * 1000
        + last * 0.25 + small;
}
double sum_doubles(int n, ...) {
    va_list ap; va_start(ap, n); double s = 0;
    for (int i = 0; i < n; i++) s += va_arg(ap, double) * (i + 1);
    va_end(ap); return s;
}
// Upper bits deliberately left dirty where the convention allows it.
__attribute__((noinline)) int8_t neg_byte(void) { int64_t r; __asm__ volatile("" : "=r"(r) : "0"((int64_t)0x12345678ffffff85LL)); return (int8_t)r; }
__attribute__((noinline)) uint16_t big_short(void) { int64_t r; __asm__ volatile("" : "=r"(r) : "0"((int64_t)0x7777777700fff1LL)); return (uint16_t)r; }
char plain_char(void) { return (char)200; }

bool drive_hfa3(hfa3_fn f) { struct hfa3 r = f((struct hfa3){1.5f, 2.5f, 3.5f}); return r.a == 2.5f && r.b == 5.0f && r.c == 3.0f; }
bool drive_big(big_fn f) { struct big r = f((struct big){1, 2, 3, 4, 5}); return r.a == 2 && r.b == 4 && r.c == 6 && r.d == 8 && r.e == 10; }
bool drive_mixed(mixed_fn f) { struct mixed r = f((struct mixed){-5, 9}); return r.a == -14 && r.b == 2; }
bool drive_fi(fi_fn f) { struct fi r = f((struct fi){0.75, -3}); return r.d == 3.0 && r.i == 97; }
bool drive_spill(spill_fn f) {
    double r = f(1, 2, 3, 4, 5, 6, 7, (struct mixed){8, 9}, 0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5,
                 (struct hfa3){1, 2, 3}, (struct bytes3){1, 2, 3}, (struct big){1, 2, 3, 4, 5}, 8.0f, -4);
    return r == spill(1, 2, 3, 4, 5, 6, 7, (struct mixed){8, 9}, 0.5, 1.5, 2.5, 3.5, 4.5, 5.5, 6.5,
                 (struct hfa3){1, 2, 3}, (struct bytes3){1, 2, 3}, (struct big){1, 2, 3, 4, 5}, 8.0f, -4);
}
