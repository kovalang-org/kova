#include <stdint.h>

// C records aligned to 16 passed by value. On the stack each starts at a
// multiple of its alignment in the outgoing area; in registers it is two eightbytes.
struct a16 { _Alignas(16) int64_t x; int64_t y; };          // INTEGER, INTEGER, aligned 16
struct m16 { _Alignas(16) double a; double b; double c; };  // MEMORY, aligned 16
struct ld { int32_t tag; long double w; };                  // MEMORY (x87), aligned 16
// six ints fill the INTEGER registers: s1 at stack 0, r at stack 16 (not 8), s2 after it
int32_t stack16(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t s1, struct a16 r, int64_t s2);
int32_t reg16(int64_t a, struct a16 r, int64_t b);
int32_t mem16(int32_t k, struct m16 m, int64_t s);
int32_t mem16b(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f, int64_t s1, struct m16 m, int64_t s2);
int32_t ld_tag(int64_t s1, struct ld l);
void ld_fill(struct ld *l);
