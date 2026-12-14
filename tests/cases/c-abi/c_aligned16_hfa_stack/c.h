// Records of floats aligned to 16 bytes, by a member and by their own attribute, passed on the
// stack once every float register is taken, each after a float.
#include <stdint.h>
#include <stdbool.h>
struct member16 { _Alignas(16) double a; double b; };
struct own16 { float a; float b; float c; float d; } __attribute__((aligned(16)));

int64_t on_stack(double a, double b, double c, double d, double e, double f, double g, double h,
                 float k, struct member16 x, float j, struct own16 y, float i);

typedef int64_t (*stack_fn)(double, double, double, double, double, double, double, double,
                            float, struct member16, float, struct own16, float);
bool drive_stack(stack_fn f);
