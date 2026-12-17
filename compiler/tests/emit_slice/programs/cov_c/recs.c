#include "c.h"
struct pair make_pair(double x, double y) { struct pair p = { x, y }; return p; }
struct mixed make_mixed(int64_t a, double b) { struct mixed m = { a, b }; return m; }
struct big make_big(int64_t a) { struct big r = { a, a + 1, a + 2, 3 }; return r; }
int64_t take_big(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g, struct big r, struct small3 s) {
    return a + b + c + d + e + f + g + r.a + r.b + r.c + r.d + s.a + s.b + s.c;
}
long double half(long double x) { return x / 2; }
int64_t apply(unary_fn f, int64_t x) { return f(x); }
int64_t apply_stack(stack_fn f, struct small3 s) { return f(1, 2, 3, 4, 5, 6, 7, 8, s); }
int64_t twice(int64_t x) { return 2 * x; }
