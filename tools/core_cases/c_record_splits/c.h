#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

// More register-or-stack splits for C records by value, each checked by its
// Clang callee: both banks nearly full, eightbytes of every mix, short tails,
// stack records between stack scalars, a variadic callee, and the order in
// which operands read a record a later operand changes.

struct mixed { int32_t i; double d; };          // INTEGER, SSE
struct words { int64_t x; int64_t y; };          // INTEGER, INTEGER
struct duo { double x; double y; };              // SSE, SSE
struct f4 { float a, b, c, d; };                 // SSE, SSE (two floats each)
struct fi { float f; int32_t i; };               // one INTEGER eightbyte
struct cd { uint8_t c; double d; };              // INTEGER, SSE
struct dc { double d; uint8_t c; };              // SSE, INTEGER 1-byte tail
struct b9 { uint8_t a[9]; };                     // INTEGER, INTEGER 1-byte tail
struct h7 { uint16_t a[7]; };                    // INTEGER, INTEGER 6-byte tail
struct one_f { float x; };                       // SSE 4 bytes
struct c5 { uint8_t a[5]; };                     // INTEGER 5
struct c7 { uint8_t a[7]; };                     // INTEGER 7
union di { double d; int64_t i; };               // INTEGER
union ff { float f[2]; double d; };              // SSE
struct inner { float a, b; };
struct outer { struct inner in; int32_t x; };    // SSE, INTEGER
struct big3 { double a, b; int32_t c; };         // MEMORY
struct bools { bool a; bool b; int16_t c; };     // INTEGER 4

// both banks nearly full: 5 ints + 7 doubles; m1 fits (last of each), m2 to stack, then k, z stack.
int32_t near_full(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e,
                  double f0, double f1, double f2, double f3, double f4_, double f5, double f6,
                  struct mixed m1, struct mixed m2, int32_t k, double z);
// sse full: m to stack, then n takes r9 (last int), w to stack, z stack
int32_t sse_spill(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e,
                  double f0, double f1, double f2, double f3, double f4_, double f5, double f6, double f7,
                  struct mixed m, int64_t n, struct words w, double z);
int32_t shapes(struct f4 a, struct fi b, struct cd c, struct dc d);
int32_t tails(struct b9 a, struct h7 b, struct one_f c, struct c5 d, struct c7 e, struct bools f);
int32_t unions(union di a, union ff b, struct outer o);
// a MEMORY result (rdi taken): 4 ints, then w needs 2 with one left -> stack; then t takes r9
struct big3 mem_result(int64_t a, int64_t b, int64_t c, int64_t d, struct words w, int64_t t);
// stack records interleaved with stack scalars, each 8-rounded
int32_t stack_mix(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, int64_t f,
                  struct c5 x, int8_t y, struct dc z, int16_t q, struct big3 r, struct one_f s);
// variadic with records in the fixed prefix
double vsum(struct duo d, struct mixed m, int32_t n, ...);
struct mixed *mixed_new(int32_t i, double d);
struct big3 *big3_new(void);
// changes the record it points at; returns its argument
int32_t poke_mixed(struct mixed *p, int32_t v);
int32_t poke_big3(struct big3 *p, int32_t v);
int32_t order_reg(struct mixed m, int32_t v);
int32_t order_stack(struct big3 b, int32_t v);
int32_t check_mixed(struct mixed m, int32_t i, double d);
