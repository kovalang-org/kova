#include <stdarg.h>
#include <stdio.h>
#include <string.h>

#include "c.h"

int render(char *out, size_t size, const char *spec, ...) {
    va_list ap;
    va_start(ap, spec);
    size_t used = 0;
    int count = 0;
    out[0] = 0;
    for (const char *p = spec; *p; p++, count++) {
        char piece[64];
        switch (*p) {
        case 'i': snprintf(piece, sizeof piece, "%d", va_arg(ap, int)); break;
        case 'u': snprintf(piece, sizeof piece, "%u", va_arg(ap, unsigned)); break;
        case 'l': snprintf(piece, sizeof piece, "%lld", (long long)va_arg(ap, int64_t)); break;
        case 'd': snprintf(piece, sizeof piece, "%g", va_arg(ap, double)); break;
        case 's': snprintf(piece, sizeof piece, "%s", va_arg(ap, const char *)); break;
        case 'n': {
            const char *text = va_arg(ap, const char *);
            snprintf(piece, sizeof piece, "%s", text ? text : "null");
            break;
        }
        case 'w': *va_arg(ap, int *) = 42 + count; snprintf(piece, sizeof piece, "w"); break;
        default: va_end(ap); return -1;
        }
        size_t n = strlen(piece);
        if (used + n + 2 > size) {
            va_end(ap);
            return -2;
        }
        if (used != 0) out[used++] = ' ';
        memcpy(out + used, piece, n + 1);
        used += n;
    }
    va_end(ap);
    return count < 0 ? -1 : (int)used;
}

float halve(float x, int8_t bias) { return x / 2.0f + (float)bias; }
