// Of the C library that a program without one gets (`os/browser/libc.h`): what the runtime and `std`'s C use, and
// nothing else, so that a call of another function is an error where it is compiled.
#pragma once
// WebAssembly always rounds to the nearest.
#define FE_TONEAREST 0
static inline int fegetround(void) {
    return FE_TONEAREST;
}
