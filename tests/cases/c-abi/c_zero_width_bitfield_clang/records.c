#include "c.h"

union float_or_zero float_step(union float_or_zero v) { v.value += 0.5f; return v; }
union doubles_or_zero doubles_step(union doubles_or_zero v) { v.d.a += 1.0; v.d.d -= 1.0; return v; }
union zero_or_pair pair_step(union zero_or_pair v) { v.pair.a += 1.0f; v.pair.b -= 1.0f; return v; }
struct union_then_float then_step(struct union_then_float v) { v.u.value += 0.5f; v.f -= 0.5f; return v; }

float sum(union float_or_zero f, union doubles_or_zero d, union zero_or_pair p, struct union_then_float t, float tail) {
    return f.value + (float)(d.d.a + d.d.b + d.d.c + d.d.d) + p.pair.a + p.pair.b + t.u.value + t.f + tail;
}

bool drive(float_fn f, doubles_fn d, pair_fn p, then_fn t) {
    union float_or_zero rf = f((union float_or_zero){.value = 1.25f});
    union doubles_or_zero rd = d((union doubles_or_zero){.d = {1, 2, 3, 4}});
    union zero_or_pair rp = p((union zero_or_pair){.pair = {0.5f, 4.0f}});
    struct union_then_float rt = t((struct union_then_float){.u = {.value = 1.5f}, .f = 2.5f});
    return rf.value == 2.5f && rd.d.a == 2 && rd.d.b == 4 && rd.d.c == 6 && rd.d.d == 8 && rp.pair.a == 1.0f &&
           rp.pair.b == 8.0f && rt.u.value == 3.0f && rt.f == 5.0f;
}
