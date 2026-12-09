#ifndef KOVA_UNNAMED_BITFIELD_RECORDS_H
#define KOVA_UNNAMED_BITFIELD_RECORDS_H
#include <stdbool.h>
#include <stdint.h>

// An unnamed bit-field pads but names no member. Each of these shares its eight bytes with
// an integer, or sits in a record too large for registers, so x86-64's GCC, which counts it
// as an integer, and Clang, which ignores it, pass the record alike.
struct beside_int { uint64_t word; unsigned : 5; int32_t n; };
struct beside_short { float value; unsigned : 3; int16_t n; };
struct large { uint64_t a, b; unsigned : 5; float value; };

typedef struct beside_int (*beside_int_fn)(struct beside_int);
typedef struct beside_short (*beside_short_fn)(struct beside_short);
typedef struct large (*large_fn)(struct large);

struct beside_int beside_int_step(struct beside_int v);
struct beside_short beside_short_step(struct beside_short v);
struct large large_step(struct large v);
bool drive(beside_int_fn i, beside_short_fn s, large_fn l);
#endif
