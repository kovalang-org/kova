#include "c.h"

uint32_t by_value(int32_t a, int32_t b, int32_t c, int32_t d, int32_t e, int32_t f, struct pair x, double y) {
    if (a != 11 || b != 22 || c != 33 || d != 44 || e != 55 || f != 66 || x.d != 12.25 || y != 9.125) return 0;
    return x.u;
}

uint32_t by_value_fits(int32_t a, struct pair x, double y) {
    if (a != 7 || x.d != -0.5 || y != 9.125) return 0;
    return x.u;
}

int32_t sse_full(double a, double b, double c, double d, double e, double f, double g, double h,
                 struct pair x, struct duo w, int32_t n, double tail) {
    if (a != 1.0 || b != 2.0 || c != 3.0 || d != 4.0 || e != 5.0 || f != 6.0 || g != 7.0 || h != 8.0) return 1;
    if (x.d != 2.5 || x.u != 4000000000u) return 2;
    if (w.x != 0.75 || w.y != -1.5) return 3;
    if (n != -42) return 4;
    if (tail != 100.0) return 5;
    return 0;
}

int64_t words_late(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, struct words w, int64_t f) {
    if (a != 1 || b != 2 || c != 3 || d != 4 || e != 5) return -1;
    if (w.x != 600 || w.y != -700) return -2;
    return f;
}

int32_t partial(struct vec3 v, struct trio t, struct bytes3 b, struct mixed m, union int_or_float u) {
    if (v.x != 1.5f || v.y != -2.5f || v.z != 3.25f) return 1;
    if (t.a != -3 || t.b != 30000 || t.c != -30000) return 2;
    if (b.a[0] != 200 || b.a[1] != 1 || b.a[2] != 255) return 3;
    if (m.tag != -9 || m.scale != 0.125f || m.weight != 1e300) return 4;
    if (u.i != -123456) return 5;
    return 0;
}

int64_t memory(struct big b, int8_t k, struct packed p, int32_t n) {
    if (b.a != 1 || b.b != -2 || b.c != 3 || b.d != 4.5) return -1;
    if (k != -5) return -2;
    if (p.c != 250 || p.i != -77) return -3;
    return n;
}

struct big scaled(struct big b, int8_t k) {
    return (struct big){b.a * k, b.b * k, b.c * k, b.d * k};
}

struct pair pair_twice(struct pair p) {
    return (struct pair){p.d * 2.0, p.u * 2u};
}

// A pointer off its alignment is wrong in C, though x86-64 would read through it.
int64_t ipair_sum(const struct ipair *p) {
    if ((uintptr_t)p % _Alignof(struct ipair) != 0) return -1;
    return p->a + p->b;
}

void ipair_bump(struct ipair *p) {
    p->a += 1;
    p->b += 100;
}

struct span span_tail(struct span s, size_t from) {
    if (s.data == NULL || from > s.len) return (struct span){NULL, 0};
    return (struct span){s.data + from, s.len - from};
}

int64_t span_sum(struct span s) {
    if (s.data == NULL) return -1;
    int64_t sum = 0;
    for (size_t i = 0; i < s.len; i++) sum += s.data[i];
    return sum;
}
