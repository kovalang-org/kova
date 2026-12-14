// Each argument weighs differently, so a misplaced one shows in the run.
#include "c.h"
int64_t in_registers(int32_t k, struct member16 r, int32_t j) { return k + 10 * r.a + 100 * r.b + 1000 * j; }
int64_t on_stack(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g, int64_t h,
                 int32_t k, struct member16 r, int32_t j) {
    return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h + in_registers(k, r, j) * 100;
}
struct member16 step(int32_t k, struct member16 r) { r.a += k; r.b -= k; return r; }

bool drive_registers(registers_fn f) { struct member16 r = {2, 3}; return f(1, r, 6) == in_registers(1, r, 6); }
bool drive_stack(stack_fn f) {
    struct member16 r = {2, 3};
    return f(1, 2, 3, 4, 5, 6, 7, 8, 9, r, 6) == on_stack(1, 2, 3, 4, 5, 6, 7, 8, 9, r, 6);
}
bool drive_step(step_fn f) { struct member16 r = f(3, (struct member16){10, 20}); return r.a == 13 && r.b == 17; }
