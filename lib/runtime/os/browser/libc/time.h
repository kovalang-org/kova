// Of the C library that a program without one gets (`os/browser/libc.h`): what the runtime and `std`'s C use, and
// nothing else, so that a call of another function is an error where it is compiled.
#pragma once
// Declared for a vendored header whose function nothing calls.
typedef long long time_t;
time_t time(time_t *into);
