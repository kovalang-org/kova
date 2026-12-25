// What a program for Windows needs that neither the runtime, Kova's code nor a DLL of the system's has, and that a
// C toolchain brings with its start-up files: built apart from the runtime, so that where one links the program
// its own is taken.
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

// C that uses floating point names it.
int _fltused = 0x9875;

// `std`'s C names it in its checks' failures. 32: as the runtime's `snprintf` (`os/windows/system.h`).
int fprintf(FILE *file, const char *format, ...) {
    va_list args;
    va_start(args, format);
    const int n = __stdio_common_vfprintf(32, file, format, NULL, args);
    va_end(args);
    return n;
}

int printf(const char *format, ...) {
    va_list args;
    va_start(args, format);
    const int n = __stdio_common_vfprintf(32, stdout, format, NULL, args);
    va_end(args);
    return n;
}

// Clang calls it to divide numbers of 128 bits, as the runtime does to print a large one with fixed places.
unsigned __int128 __udivti3(unsigned __int128 n, unsigned __int128 by) {
    unsigned __int128 quotient = 0, rest = 0;
    for (int at = 127; at >= 0; at--) {
        const bool high = rest >> 127 != 0; // which the next line loses
        rest = rest << 1 | (n >> at & 1);
        quotient <<= 1;
        if (high || rest >= by) rest -= by, quotient |= 1;
    }
    return quotient;
}

#if defined(__x86_64__)
#include "arch/x86_64/stack_probe.h"
#elif defined(__aarch64__)
#include "arch/arm64/stack_probe.h"
#endif
