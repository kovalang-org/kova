#include "c.h"

int32_t stack16(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t s1, struct a16 r, int64_t s2) {
    if (a != 1 || b != 2 || c != 3 || d != 4 || e != 5 || f != 6) return 1;
    if (s1 != 70) return 2;
    if (r.x != 80 || r.y != 81) return 3;
    if (s2 != 90) return 4;
    return 0;
}
int32_t reg16(int64_t a, struct a16 r, int64_t b) { return a == 1 && r.x == 80 && r.y == 81 && b == 2 ? 0 : 1; }
int32_t mem16(int32_t k, struct m16 m, int64_t s) { return k == 3 && m.a == 1.5 && m.b == 2.5 && m.c == 3.5 && s == 4 ? 0 : 1; }
int32_t mem16b(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t s1, struct m16 m, int64_t s2) {
    if (a != 1 || f != 6 || s1 != 70) return 1;
    if (m.a != 1.5 || m.b != 2.5 || m.c != 3.5) return 2;
    if (s2 != 90) return 3;
    return 0;
}
int32_t ld_tag(int64_t s1, struct ld l) { return s1 == 5 && l.w == 0.25L ? l.tag : -1; }
void ld_fill(struct ld *l) { l->w = 0.25L; }
