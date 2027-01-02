#include "c.h"

amount echo_pair(amount x) { return x; }
struct kova_u256 echo_words(struct kova_u256 x) { return x; }
void write_words(struct kova_u256 *out, const struct kova_u256 *x) { *out = *x; }
struct batch echo_batch(struct batch x) { return x; }
amount spilled(uint8_t a, uint16_t b, uint32_t c, uint64_t d, uint64_t e, uint64_t f, amount x, double scale, uint8_t z) {
    return a == 1 && b == 2 && c == 3 && d == 4 && e == 5 && f == 6 && scale == 1.25 && z == 7 ? x : 0;
}
amount callback(amount (*f)(amount), amount x) { return f(x); }
struct kova_u256 apply(struct kova_u256 (*f)(struct kova_u256), struct kova_u256 x) { return f(x); }
struct kova_u256 words_on_stack(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e,
                                uint64_t f, uint64_t g, uint64_t h, uint8_t i, struct kova_u256 x, uint16_t j) {
    if (a != 1 || b != 2 || c != 3 || d != 4 || e != 5 || f != 6 || g != 7 || h != 8 || i != 9 || j != 10)
        x.words[3] = 0;
    return x;
}

struct kova_i256 increment(struct kova_i256 x) {
    for (int i = 0; i < 4; ++i)
        if (++x.words[i]) break;
    return x;
}
delta subtract(delta x, delta y) { return x - y; }
delta packed(uint64_t a, uint64_t b, uint64_t c, uint64_t d, uint64_t e, uint64_t f,
             uint64_t g, uint64_t h, uint8_t i, uint8_t pad, delta x, uint16_t j, uint8_t k, delta y) {
    if (a != 1 || b != 2 || c != 3 || d != 4 || e != 5 || f != 6 || g != 7 || h != 8 || i != 9 || pad != 12 || j != 10 || k != 11)
        return 0;
    return x - y;
}
struct token echo_token(struct token x) { return x; }
struct record echo_record(struct record x) { return x; }
struct token token_call(struct token (*f)(struct token), struct token x) { return f(x); }
