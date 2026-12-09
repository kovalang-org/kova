#include <stdarg.h>

#include "c.h"

struct sse_int make_sse_int(double d, int32_t i) { return (struct sse_int){d, i}; }
struct padded make_padded(char c, double d) { return (struct padded){c, d}; }
union int_or_float make_int_or_float(int32_t i) { return (union int_or_float){.i = i}; }
union floats make_floats(double d) { return (union floats){.d = d}; }
struct nested make_nested(float a) { return (struct nested){{a}, a * 2, -7}; }
struct grid make_grid(float a) { return (struct grid){{{a, a + 1}, {a + 2, a + 3}}}; }
struct bytes3 make_bytes3(int8_t a) { return (struct bytes3){{a, (int8_t)-a, 9}}; }
struct flag_weight make_flag_weight(bool b, float w) { return (struct flag_weight){b, w}; }
struct lone make_lone(float x) { return (struct lone){x * 3}; }
struct mixed_words make_mixed_words(int32_t i) { return (struct mixed_words){0.5f, i, 9.5}; }
struct packed make_packed(int32_t i) { return (struct packed){'q', i}; }

struct sse_int sum_doubles(int32_t n, ...) {
    va_list ap;
    va_start(ap, n);
    double s = 0;
    for (int32_t k = 0; k < n; k++) s += va_arg(ap, double);
    va_end(ap);
    return (struct sse_int){s, n};
}

// The program's exports, declared with the layouts C sees.
struct SseInt { double d; int32_t i; };
struct Nested { struct { float a; } in; float b; int32_t c; };
struct FlagWeight { bool b; float w; };
struct Lone { float x; };
struct Wide { int64_t a, b; uint8_t c; };
struct Words { uint8_t a, b; uint16_t c; uint32_t d; uint8_t e; };
extern struct SseInt kova_sse_int(int32_t s);
extern struct Nested kova_nested(int32_t s);
extern struct FlagWeight kova_flag_weight(int32_t s);
extern struct Lone kova_lone(int32_t s);
extern struct Wide kova_wide(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f);
extern struct Words kova_words(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t g);

int check_exports(int32_t s) {
    struct SseInt si = kova_sse_int(s);
    if (si.d != s * 0.5 || si.i != -s) return 1;
    struct Nested n = kova_nested(s);
    if (n.in.a != (float)s || n.b != 1.5f || n.c != -s) return 2;
    struct FlagWeight fw = kova_flag_weight(s);
    if (!fw.b || fw.w != 0.25f) return 3;
    struct Lone l = kova_lone(s);
    if (l.x != (float)s * 3) return 4;
    // A MEMORY result's destination moves the sixth integer to the stack.
    struct Wide w = kova_wide(1, 2, 3, 4, 5, 6);
    if (w.a != 21 || w.b != 6 || w.c != 1) return 5;
    // A registers result keeps all six integer registers; the seventh is on the stack.
    struct Words x = kova_words(1, 2, 3, 4, 5, 6, 7);
    if (x.a != 1 || x.b != 7 || x.c != 60000 || x.d != 4000000000u || x.e != 28) return 6;
    return 0;
}
