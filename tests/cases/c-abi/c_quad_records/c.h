#ifndef KOVA_QUAD_RECORDS_H
#define KOVA_QUAD_RECORDS_H
#include <stdbool.h>
#include <stdint.h>

// A `long double` is IEEE quad precision on arm64 Linux, where a record of one to four
// of them travels one to a vector register, and x87's 80 bits on x86-64 Linux, where it
// travels in memory. Android uses IEEE quad precision on both architectures.
struct quad1 { long double x; };
struct quad2 { long double a, b; };
struct quad4 { long double a, b, c, d; };
struct __attribute__((aligned(64))) wide64 { uint64_t n; };

// On arm64: `d` in v0, `p` in v1 and v2, `f` in v3, `one` in v4, then `four` finds too
// few vector registers left and goes on the stack, and `tail` after it; the result in v0–v3.
typedef struct quad4 (*quad_fn)(double d, struct quad2 p, float f, struct quad1 one, struct quad4 four, double tail);

struct quad4 quad_mix(double d, struct quad2 p, float f, struct quad1 one, struct quad4 four, double tail);
quad_fn quad_get(void);
bool quad_drive(quad_fn f);
void quad_scramble(void);
struct quad1 quad1_of(double x);
struct quad2 quad2_of(double a, double b);
struct quad4 quad4_of(double a, double b, double c, double d);
bool quad_check(struct quad4 v, double a, double b, double c, double d);
bool wide_check(const struct wide64 *value, uint64_t n);
// After eight vector registers a stacked double leaves a gap before the last quad.
typedef struct quad1 (*quad_pressure_fn)(struct quad1, struct quad1, struct quad1, struct quad1,
                                         struct quad1, struct quad1, struct quad1, struct quad1,
                                         double, struct quad1);
quad_pressure_fn quad_pressure_get(void);
bool quad_pressure_drive(quad_pressure_fn f);
#endif
