#include <stdarg.h>
#include "c.h"

int64_t sum_ints(int32_t n, ...) {
    va_list ap;
    va_start(ap, n);
    int64_t total = 0;
    for (int32_t i = 0; i < n; i++) total += va_arg(ap, int32_t);
    va_end(ap);
    return total;
}

uint32_t mix(uint32_t a, uint8_t b) { return a * 31u + b; }
