#ifndef KOVA_LONG_DOUBLE_RECORDS_H
#define KOVA_LONG_DOUBLE_RECORDS_H
#include <stdbool.h>
#include <stdint.h>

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
// Bit-fields beside fields the language has, and a `long double`: the struct is copied
// whole and passed by value, the bit-fields read in C.
struct flagword {
    unsigned ready : 1;
    unsigned level : 3;
    int32_t count;
    long double weight;
};
static inline struct flagword flagword_make(void) {
    struct flagword f = {0};
    f.ready = 1;
    f.level = 5;
    f.weight = 0.5L;
    return f;
}
static inline unsigned flagword_level(const struct flagword *f) { return f->level; }
static inline struct flagword flagword_bump(struct flagword f) {
    f.level += 1;
    f.count += 10;
    return f;
}
#endif
