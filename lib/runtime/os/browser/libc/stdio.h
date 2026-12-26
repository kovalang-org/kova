// Of the C library that a program without one gets (`os/browser/libc.h`): what the runtime and `std`'s C use, and
// nothing else, so that a call of another function is an error where it is compiled.
#pragma once
#include <stdarg.h>
#include <stddef.h>

// The console, by the number `kova_js_write` takes.
typedef struct kova_console FILE;
#define stdout ((FILE *)1)
#define stderr ((FILE *)2)
#define KOVA_SYS_OWN_PRINTF 1
// They write integers, strings, `%c`, `%p`, `%.*f` and `%.*e`, with widths, `-` and `0`.
int snprintf(char *restrict to, size_t size, const char *restrict format, ...) __attribute__((format(printf, 3, 4)));
int vsnprintf(char *restrict to, size_t size, const char *restrict format, va_list args);
int fprintf(FILE *restrict to, const char *restrict format, ...) __attribute__((format(printf, 2, 3)));
int printf(const char *restrict format, ...) __attribute__((format(printf, 1, 2)));
