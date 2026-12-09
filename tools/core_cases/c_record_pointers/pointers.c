#include "c.h"

struct span make_span(const int32_t *data, int32_t count) {
    struct span s = { data, count };
    return s;
}

struct weighted make_weighted(const double *at, double w) {
    struct weighted x = { at, w };
    return x;
}

struct triple make_triple(int32_t *a, int64_t b) {
    struct triple t = { a, b, 0 };
    return t;
}

static int32_t twice(int32_t n) { return n * 2; }

struct action make_action(int32_t arg, int present) {
    struct action a = { present ? twice : 0, arg };
    return a;
}

struct scaled make_scaled(double w, const int32_t *at) {
    struct scaled s = { w, at };
    return s;
}

static int32_t negate(int32_t n) { return -n; }

struct steps make_steps(int first, int then) {
    struct steps s = { first ? twice : 0, then ? negate : 0 };
    return s;
}

int32_t run_action(step_fn op, int32_t arg) { return op ? op(arg) : -1; }
