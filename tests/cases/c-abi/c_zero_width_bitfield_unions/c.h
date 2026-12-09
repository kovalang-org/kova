#ifndef KOVA_ZERO_WIDTH_BITFIELD_UNIONS_H
#define KOVA_ZERO_WIDTH_BITFIELD_UNIONS_H
#include <stdbool.h>

// In a union, GCC counts a zero-width bit-field as an integer member and Clang ignores it
// (x86-64 and arm64 alike). Each record here travels the same way to both: an integer
// shares the bit-field's eight bytes, or the record is no homogeneous float aggregate
// anyway, or it is too large for registers. In a struct both ignore it.
struct words { int a, b; float c, d; };
struct float_then_zero { float value; unsigned : 0; };
struct five { float a, b, c, d, e; };
union float_or_zero { float value; unsigned : 0; };

// x86-64: INTEGER either way. arm64: an int, no HFA.
union int_or_float { int i; float value; unsigned : 0; };
// x86-64: the first eightbyte INTEGER, the second SSE. arm64: two GPRs.
union words_or_zero { struct words w; unsigned : 0; };
// The union's eight bytes hold an int too.
struct union_then_int { union float_or_zero u; int i; };
// The bit-field is the struct's, which both ignore: SSE, an HFA.
union struct_with_zero { struct float_then_zero s; };
// Twenty bytes: memory, or by reference.
union five_or_zero { struct five v; unsigned : 0; };

typedef union int_or_float (*int_fn)(union int_or_float);
typedef union words_or_zero (*words_fn)(union words_or_zero);
typedef struct union_then_int (*then_fn)(struct union_then_int);
typedef union struct_with_zero (*struct_fn)(union struct_with_zero);
typedef union five_or_zero (*five_fn)(union five_or_zero);

union int_or_float int_step(union int_or_float v);
union words_or_zero words_step(union words_or_zero v);
struct union_then_int then_step(struct union_then_int v);
union struct_with_zero struct_step(union struct_with_zero v);
union five_or_zero five_step(union five_or_zero v);
float sum(union int_or_float a, union words_or_zero b, struct union_then_int c, union struct_with_zero d,
          union five_or_zero e, float tail);
bool drive(int_fn a, words_fn b, then_fn c, struct_fn d, five_fn e);
#endif
