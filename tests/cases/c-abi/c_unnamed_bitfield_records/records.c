#include "c.h"

struct beside_int beside_int_step(struct beside_int v) { v.word += 1; v.n -= 2; return v; }
struct beside_short beside_short_step(struct beside_short v) { v.value += 0.5f; v.n += 3; return v; }
struct large large_step(struct large v) { v.a += v.b; v.value *= 4.0f; return v; }

bool drive(beside_int_fn i, beside_short_fn s, large_fn l) {
    struct beside_int bi = i((struct beside_int){.word = 40, .n = -7});
    struct beside_short bs = s((struct beside_short){.value = 1.25f, .n = 9});
    struct large lg = l((struct large){.a = 3, .b = 4, .value = 0.75f});
    return bi.word == 80 && bi.n == -14 && bs.value == 2.5f && bs.n == 18 && lg.a == 6 && lg.b == 8 &&
           lg.value == 1.5f;
}
