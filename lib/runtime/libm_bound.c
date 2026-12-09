// The shared runtime alone (the in-memory route's): code loaded beside it binds libm's
// rounding functions and `fma` through it, as the dynamic linker finds them among its
// dependencies. Its own C need not call them, as on arm64, where the compiler inlines
// them, and the linker would then drop libm: this table keeps libm one of them.
#include <math.h>

__attribute__((visibility("default"))) void (*const kova_libm_bound[])(void) = {
    (void (*)(void))floor, (void (*)(void))floorf, (void (*)(void))ceil, (void (*)(void))ceilf,
    (void (*)(void))round, (void (*)(void))roundf, (void (*)(void))rint, (void (*)(void))rintf,
    (void (*)(void))trunc, (void (*)(void))truncf, (void (*)(void))fma,  (void (*)(void))fmaf,
};
