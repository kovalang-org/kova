// Each argument weighs differently, so a misplaced one shows in the run.
#include "c.h"
int64_t on_stack(double a, double b, double c, double d, double e, double f, double g, double h,
                 float k, struct member16 x, float j, struct own16 y, float i) {
    double sum = a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + 8 * h;
    sum += 100 * (k + 10 * x.a + 100 * x.b + 1000 * j);
    sum += 10000000 * (y.a + 2 * y.b + 3 * y.c + 4 * y.d + 10 * i);
    return (int64_t)sum;
}

bool drive_stack(stack_fn f) {
    struct member16 x = {2, 3};
    struct own16 y = {4, 5, 6, 7};
    return f(1, 2, 3, 4, 5, 6, 7, 8, 9, x, 6, y, 8) == on_stack(1, 2, 3, 4, 5, 6, 7, 8, 9, x, 6, y, 8);
}
