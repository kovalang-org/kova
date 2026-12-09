#include "c.h"

union int_or_float int_step(union int_or_float v) { v.value += 0.5f; return v; }
union words_or_zero words_step(union words_or_zero v) {
    v.w.a += 1; v.w.b -= 1; v.w.c += 0.5f; v.w.d -= 0.5f;
    return v;
}
struct union_then_int then_step(struct union_then_int v) { v.u.value += 0.5f; v.i += 1; return v; }
union struct_with_zero struct_step(union struct_with_zero v) { v.s.value += 0.5f; return v; }
union five_or_zero five_step(union five_or_zero v) { v.v.a += 1.0f; v.v.e += 2.0f; return v; }

float sum(union int_or_float a, union words_or_zero b, struct union_then_int c, union struct_with_zero d,
          union five_or_zero e, float tail) {
    return a.value + (float)b.w.a + (float)b.w.b + b.w.c + b.w.d + c.u.value + (float)c.i + d.s.value + e.v.a +
           e.v.b + e.v.c + e.v.d + e.v.e + tail;
}

bool drive(int_fn a, words_fn b, then_fn c, struct_fn d, five_fn e) {
    union int_or_float ra = a((union int_or_float){.value = 1.25f});
    union words_or_zero rb = b((union words_or_zero){.w = {3, 4, 0.5f, 1.5f}});
    struct union_then_int rc = c((struct union_then_int){.u = {.value = 2.5f}, .i = 7});
    union struct_with_zero rd = d((union struct_with_zero){.s = {.value = 0.75f}});
    union five_or_zero re = e((union five_or_zero){.v = {1, 2, 3, 4, 5}});
    return ra.value == 2.5f && rb.w.a == 6 && rb.w.b == 8 && rb.w.c == 1.0f && rb.w.d == 3.0f && rc.u.value == 5.0f &&
           rc.i == 14 && rd.s.value == 1.5f && re.v.a == 2 && re.v.c == 6 && re.v.e == 10;
}
