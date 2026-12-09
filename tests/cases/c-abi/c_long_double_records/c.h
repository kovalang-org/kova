#ifndef KOVA_LONG_DOUBLE_RECORDS_H
#define KOVA_LONG_DOUBLE_RECORDS_H
#include <stdbool.h>

// On arm64 macOS a `long double` is a `double`: `one` and `hfa` are records of doubles
// only, which travel one to a `d` register, and `mixed`, sixteen bytes with a `float`,
// in two general registers. On Linux each `long double` takes sixteen bytes.
struct ld_one { long double x; };
struct ld_hfa { long double a; double b; long double c[2]; };
struct ld_mixed { float f; long double x; };

typedef struct ld_hfa (*ld_fn)(struct ld_one one, struct ld_hfa hfa, struct ld_mixed mixed, double tail);

struct ld_hfa ld_mix(struct ld_one one, struct ld_hfa hfa, struct ld_mixed mixed, double tail);
ld_fn ld_get(void);
bool ld_drive(ld_fn f);
void ld_scramble(void);
struct ld_one ld_one_of(double x);
struct ld_hfa ld_hfa_of(double a, double b, double c, double d);
struct ld_mixed ld_mixed_of(float f, double x);
bool ld_one_check(struct ld_one v, double x);
bool ld_hfa_check(struct ld_hfa v, double a, double b, double c, double d);
bool ld_mixed_check(struct ld_mixed v, float f, double x);
#endif
