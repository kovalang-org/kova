// `a * b + c` in C, one expression, which Clang fuses at `-O0` too, unless told not to.
static inline double muladd_inline(double a, double b, double c) { return a * b + c; }

// Defined in `vendor/muladd.c`, a source of the package.
double muladd(double a, double b, double c);
