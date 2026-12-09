#include "c.h"

union float_or_bits float_step(union float_or_bits v) { v.value += 0.5f; return v; }
union double_or_bits double_step(union double_or_bits v) { v.value *= 3.0; return v; }
union pair_or_bits pair_step(union pair_or_bits v) { v.pair.a += 1.0f; v.pair.b -= 1.0f; return v; }
struct word_then_float word_step(struct word_then_float v) { v.word += 1; v.value += 0.5f; return v; }

float sum(union float_or_bits f, union double_or_bits d, union pair_or_bits p, struct word_then_float w, float tail) {
    return f.value + (float)d.value + p.pair.a + p.pair.b + (float)w.word + w.value + tail;
}

bool drive(float_fn f, double_fn d, pair_fn p, word_fn w) {
    union float_or_bits rf = f((union float_or_bits){.value = 1.25f});
    union double_or_bits rd = d((union double_or_bits){.value = 2.5});
    union pair_or_bits rp = p((union pair_or_bits){.pair = {0.5f, 4.0f}});
    struct word_then_float rw = w((struct word_then_float){.word = 17, .value = 1.25f});
    return rf.value == 2.5f && rd.value == 5.0 && rp.pair.a == 1.0f && rp.pair.b == 8.0f && rw.word == 34 &&
           rw.value == 2.5f;
}
