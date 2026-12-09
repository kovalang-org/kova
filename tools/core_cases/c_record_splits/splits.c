#include "c.h"
#include <stdarg.h>
#include <string.h>

int32_t near_full(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e,
                  double f0, double f1, double f2, double f3, double f4_, double f5, double f6,
                  struct mixed m1, struct mixed m2, int32_t k, double z) {
    if (a != 1 || b != 2 || c != 3 || d != 4 || e != 5) return 1;
    if (f0 != 0.5 || f1 != 1.5 || f2 != 2.5 || f3 != 3.5 || f4_ != 4.5 || f5 != 5.5 || f6 != 6.5) return 2;
    if (m1.i != -11 || m1.d != 11.25) return 3;
    if (m2.i != -22 || m2.d != 22.25) return 4;
    if (k != 77 || z != -0.125) return 5;
    return 0;
}
int32_t sse_spill(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e,
                  double f0, double f1, double f2, double f3, double f4_, double f5, double f6, double f7,
                  struct mixed m, int64_t n, struct words w, double z) {
    if (a != 1 || b != 2 || c != 3 || d != 4 || e != 5) return 1;
    if (f0 != 0.5 || f1 != 1.5 || f2 != 2.5 || f3 != 3.5 || f4_ != 4.5 || f5 != 5.5 || f6 != 6.5 || f7 != 7.5) return 2;
    if (m.i != 9 || m.d != -9.5) return 3;
    if (n != 123456789012) return 4;
    if (w.x != -1 || w.y != 1) return 5;
    if (z != 3.0) return 6;
    return 0;
}
int32_t shapes(struct f4 a, struct fi b, struct cd c, struct dc d) {
    if (a.a != 1.0f || a.b != 2.0f || a.c != 3.0f || a.d != 4.0f) return 1;
    if (b.f != 0.25f || b.i != -5) return 2;
    if (c.c != 0xAB || c.d != 2.75) return 3;
    if (d.d != -8.0 || d.c != 0xCD) return 4;
    return 0;
}
int32_t tails(struct b9 a, struct h7 b, struct one_f c, struct c5 d, struct c7 e, struct bools f) {
    for (int i = 0; i < 9; i++) if (a.a[i] != (uint8_t)(10 + i)) return 1;
    for (int i = 0; i < 7; i++) if (b.a[i] != (uint16_t)(1000 * i + 7)) return 2;
    if (c.x != 6.5f) return 3;
    for (int i = 0; i < 5; i++) if (d.a[i] != (uint8_t)(200 + i)) return 4;
    for (int i = 0; i < 7; i++) if (e.a[i] != (uint8_t)(100 + i)) return 5;
    if (!f.a || f.b || f.c != -2) return 6;
    return 0;
}
int32_t unions(union di a, union ff b, struct outer o) {
    if (a.i != -77777777777) return 1;
    if (b.f[0] != 1.25f || b.f[1] != -1.25f) return 2;
    if (o.in.a != 0.5f || o.in.b != 0.75f || o.x != 31) return 3;
    return 0;
}
struct big3 mem_result(int64_t a, int64_t b, int64_t c, int64_t d, struct words w, int64_t t) {
    struct big3 r = {0, 0, -1};
    if (a != 1 || b != 2 || c != 3 || d != 4) return r;
    if (w.x != 40 || w.y != 50) { r.c = -2; return r; }
    if (t != 60) { r.c = -3; return r; }
    r.a = 1.5; r.b = 2.5; r.c = 99;
    return r;
}
int32_t stack_mix(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f,
                  struct c5 x, int8_t y, struct dc z, int16_t q, struct big3 r, struct one_f s) {
    if (a != 1 || b != 2 || c != 3 || d != 4 || e != 5 || f != 6) return 1;
    for (int i = 0; i < 5; i++) if (x.a[i] != (uint8_t)(200 + i)) return 2;
    if (y != -3) return 3;
    if (z.d != -8.0 || z.c != 0xCD) return 4;
    if (q != -300) return 5;
    if (r.a != 1.0 || r.b != 2.0 || r.c != 3) return 6;
    if (s.x != 6.5f) return 7;
    return 0;
}
double vsum(struct duo d, struct mixed m, int32_t n, ...) {
    va_list ap; va_start(ap, n);
    double s = d.x + d.y + m.i + m.d;
    for (int i = 0; i < n; i++) s += va_arg(ap, double);
    va_end(ap);
    return s;
}
struct mixed *mixed_new(int32_t i, double d) { struct mixed *p = malloc(sizeof *p); p->i = i; p->d = d; return p; }
struct big3 *big3_new(void) { struct big3 *p = malloc(sizeof *p); p->a = 1; p->b = 2; p->c = 3; return p; }
int32_t poke_mixed(struct mixed *p, int32_t v) { p->i = v; p->d = v; return v; }
int32_t poke_big3(struct big3 *p, int32_t v) { p->c = v; return v; }
int32_t order_reg(struct mixed m, int32_t v) { return m.i == 1 && m.d == 2.0 && v == 5 ? 0 : 1 + m.i; }
int32_t order_stack(struct big3 b, int32_t v) { return b.c == 3 && v == 5 ? 0 : 100 + b.c; }
int32_t check_mixed(struct mixed m, int32_t i, double d) { return m.i == i && m.d == d ? 0 : 1; }
