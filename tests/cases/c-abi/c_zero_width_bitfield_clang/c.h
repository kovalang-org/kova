#ifndef KOVA_ZERO_WIDTH_BITFIELD_CLANG_H
#define KOVA_ZERO_WIDTH_BITFIELD_CLANG_H
#include <stdbool.h>

// Clang ignores a union's zero-width bit-field: each of these is a homogeneous float aggregate.
struct float_pair { float a, b; };
struct doubles { double a, b, c, d; };
union float_or_zero { float value; unsigned : 0; };
union doubles_or_zero { struct doubles d; unsigned : 0; };
union zero_or_pair { unsigned : 0; struct float_pair pair; };
struct union_then_float { union float_or_zero u; float f; };

typedef union float_or_zero (*float_fn)(union float_or_zero);
typedef union doubles_or_zero (*doubles_fn)(union doubles_or_zero);
typedef union zero_or_pair (*pair_fn)(union zero_or_pair);
typedef struct union_then_float (*then_fn)(struct union_then_float);

union float_or_zero float_step(union float_or_zero v);
union doubles_or_zero doubles_step(union doubles_or_zero v);
union zero_or_pair pair_step(union zero_or_pair v);
struct union_then_float then_step(struct union_then_float v);
// In s0, d1 to d4, s5 and s6; with one vector register left, the struct and the float on the stack.
float sum(union float_or_zero f, union doubles_or_zero d, union zero_or_pair p, struct union_then_float t, float tail);
bool drive(float_fn f, doubles_fn d, pair_fn p, then_fn t);
#endif
