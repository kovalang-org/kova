// Of the C library that a program without one gets (`os/browser/libc.h`): what one thread needs.
#pragma once

typedef int pthread_once_t;
#define PTHREAD_ONCE_INIT 0
static inline int pthread_once(pthread_once_t *once, void (*run)(void)) {
    if (*once == 0) *once = 1, run();
    return 0;
}
