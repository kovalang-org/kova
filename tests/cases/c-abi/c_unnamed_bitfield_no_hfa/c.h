#ifndef KOVA_UNNAMED_BITFIELD_NO_HFA_H
#define KOVA_UNNAMED_BITFIELD_NO_HFA_H
#include <stdbool.h>
#include <stdint.h>

// AAPCS64's compilers, GCC, Clang and Apple's, count an unnamed bit-field as an integer
// member, so none of these is a homogeneous float aggregate: each travels in general
// registers, not in vector ones as it would were the bit-field ignored.
struct float_pair { float a, b; };
union float_or_bits { float value; unsigned : 5; };
union double_or_bits { double value; unsigned : 7; };
union pair_or_bits { struct float_pair pair; unsigned : 5; };
struct word_then_float { uint64_t word; unsigned : 5; float value; };

typedef union float_or_bits (*float_fn)(union float_or_bits);
typedef union double_or_bits (*double_fn)(union double_or_bits);
typedef union pair_or_bits (*pair_fn)(union pair_or_bits);
typedef struct word_then_float (*word_fn)(struct word_then_float);

union float_or_bits float_step(union float_or_bits v);
union double_or_bits double_step(union double_or_bits v);
union pair_or_bits pair_step(union pair_or_bits v);
struct word_then_float word_step(struct word_then_float v);
// The four in x0 to x4, then a float in v0.
float sum(union float_or_bits f, union double_or_bits d, union pair_or_bits p, struct word_then_float w, float tail);
bool drive(float_fn f, double_fn d, pair_fn p, word_fn w);
#endif
