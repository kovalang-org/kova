#include "c.h"

// Eight values live across the call: an optimizing compiler keeps them in the registers a
// call preserves, d8–d15 on arm64.
double keep_across(churn_fn f, double seed) {
    double a = seed * 1.5, b = seed * 2.5, c = seed * 3.5, d = seed * 4.5;
    double e = seed * 5.5, g = seed * 6.5, h = seed * 7.5, i = seed * 8.5;
    double r = f(seed);
    return a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * g + 7 * h + 8 * i + r;
}
