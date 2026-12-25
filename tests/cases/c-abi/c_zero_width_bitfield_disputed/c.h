#ifndef KOVA_ZERO_WIDTH_BITFIELD_DISPUTED_H
#define KOVA_ZERO_WIDTH_BITFIELD_DISPUTED_H

// GCC counts the zero-width bit-field as an integer member, Clang ignores it.
union float_or_zero { float value; unsigned : 0; };

union float_or_zero float_step(union float_or_zero v);
void float_step_at(union float_or_zero *v);

// On x86-64 GCC counts an unnamed bit-field as an integer, Clang ignores it: `edi` or `xmm0`.
// AAPCS64's GCC and Clang both count it, so arm64 Linux passes it in `w0`.
struct float_padded { float value; unsigned : 5; };

struct float_padded padded_step(struct float_padded v);

// Its compilers agree on a vector in a struct, and Kova doesn't pass one yet.
typedef float lanes __attribute__((vector_size(16)));
struct four_lanes { lanes at; };

struct four_lanes lanes_step(int count, struct four_lanes v);

// A callback that takes the union by value: Kova's function can't be its target.
typedef float (*float_reader)(union float_or_zero v);
float read_with(float_reader read, union float_or_zero *v);
#endif
