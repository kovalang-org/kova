#include "c.h"
#include <stdarg.h>

int32_t measure(int32_t which) {
    static const int32_t all[] = {BITS_SIZE, BITS_LAST, ZEROS_SIZE, ZEROS_B, ZEROS_D, TIGHT_SIZE, TIGHT_N, SHARED_SIZE,
                                  SHARED_ALIGNMENT, FAR_SIZE, EXACT_SIZE, WIDE_SIZE, LONG_SIZE};
    return all[which];
}

struct bits bits_make(int32_t seed) {
    return (struct bits){.tag = 1, .a = -seed, .b = 1000 * seed, .c = seed, .d = -(1LL << 33), .e = -1, .f = true, .last = 7 * seed};
}
int64_t bits_sum(struct bits v) { return v.tag + v.a + v.b + v.c + v.d + v.e + v.f + v.last; }

struct zeros zeros_step(struct zeros v) { return (struct zeros){.a = v.a + 1, .b = v.b + 2, .c = v.c - 1, .d = v.d + 3}; }
struct tight tight_step(struct tight v) { return (struct tight){.tag = v.tag + 1, .a = v.a - 1, .n = v.n * 2}; }
union shared shared_step(union shared v) { return (union shared){.value = v.value * 2}; }
struct far far_step(struct far v) { return (struct far){.tag = v.tag + 1, .n = v.n + 1}; }
struct exact exact_step(struct exact v) { return (struct exact){.tag = v.tag + 1, .value = v.value + 0.25L}; }
double exact_value(const struct exact *v) { return (double)v->value; }
enum wide wide_step(enum small a, enum wide b) { return (enum wide)(b + a); }

int64_t call_bits(bits_fn f) { return bits_sum(f(4, bits_make(3))); }
double call_exact(exact_fn f) { return (double)f((struct exact){2, 1.5L}, 0.5).value; }
double call_sizes(one_fn f1, two_fn f2, three_fn f3, four_fn f4, eight_fn f8, twelve_fn f12, sixteen_fn f16) {
    struct three c = f3((struct three){{1, 2, 3}});
    struct eight e = f8((struct eight){0.5f, 1.5f});
    struct twelve t = f12((struct twelve){100, 200, 300});
    struct sixteen s = f16((struct sixteen){0.25, 0.125});
    return f1((struct one){-1}).a + f2((struct two){-300}).a + c.a[0] + 10 * c.a[1] + 100 * c.a[2] + f4((struct four){2.5f}).a +
           e.a + 10 * e.b + t.a + 2 * t.b + 3 * t.c + s.a + 10 * s.b;
}

double sum_pairs(int32_t n, ...) {
    double sum = 0;
    va_list args;
    va_start(args, n);
    for (int32_t i = 0; i < n; i++) {
        int32_t k = va_arg(args, int32_t);
        sum += k * va_arg(args, double);
    }
    va_end(args);
    return sum;
}

static int32_t wrong(const void *record, int32_t size) {
    for (int32_t i = 0; i < size; i++) {
        if (((const uint8_t *)record)[i] != size + i) return 1;
    }
    return 0;
}
#define FILL(n) struct b##n fill##n(uint8_t first) { struct b##n v; for (int i = 0; i < n; i++) v.a[i] = first + i; return v; }
FILL(1) FILL(2) FILL(3) FILL(4) FILL(5) FILL(6) FILL(7) FILL(8) FILL(9) FILL(10) FILL(11) FILL(12) FILL(13) FILL(14) FILL(15) FILL(16) FILL(17)

#define WRONG(n) wrong(&v##n, n)
#define ALL_WRONG \
    WRONG(1) + WRONG(2) + WRONG(3) + WRONG(4) + WRONG(5) + WRONG(6) + WRONG(7) + WRONG(8) + WRONG(9) + WRONG(10) + WRONG(11) + \
    WRONG(12) + WRONG(13) + WRONG(14) + WRONG(15) + WRONG(16) + WRONG(17)
int32_t rising(struct b1 v1, struct b2 v2, struct b3 v3, struct b4 v4, struct b5 v5, struct b6 v6, struct b7 v7,
    struct b8 v8, struct b9 v9, struct b10 v10, struct b11 v11, struct b12 v12, struct b13 v13, struct b14 v14,
    struct b15 v15, struct b16 v16, struct b17 v17) { return ALL_WRONG; }
int32_t falling(struct b17 v17, struct b16 v16, struct b15 v15, struct b14 v14, struct b13 v13, struct b12 v12,
    struct b11 v11, struct b10 v10, struct b9 v9, struct b8 v8, struct b7 v7, struct b6 v6, struct b5 v5,
    struct b4 v4, struct b3 v3, struct b2 v2, struct b1 v1) { return ALL_WRONG; }
int32_t call_rising(sized_fn f) {
    return f(fill1(1), fill2(2), fill3(3), fill4(4), fill5(5), fill6(6), fill7(7), fill8(8), fill9(9),
             fill10(10), fill11(11), fill12(12), fill13(13), fill14(14), fill15(15), fill16(16),
             fill17(17));
}
