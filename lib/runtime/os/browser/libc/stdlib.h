// Of the C library that a program without one gets (`os/browser/libc.h`): what the runtime and `std`'s C use, and
// nothing else, so that a call of another function is an error where it is compiled.
#pragma once
#include <stddef.h>

void *malloc(size_t n);
void *calloc(size_t n, size_t size);
void *realloc(void *p, size_t n);
void free(void *p);
int posix_memalign(void **p, size_t alignment, size_t n);
int atoi(const char *s);
unsigned long long strtoull(const char *restrict s, char **restrict end, int base);
void qsort(void *items, size_t count, size_t size, int (*order)(const void *, const void *));
// There is no environment.
static inline char *getenv(const char *name) {
    (void)name;
    return NULL;
}
_Noreturn void exit(int status);
