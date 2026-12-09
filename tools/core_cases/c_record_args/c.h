#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

// C records passed by value. A record whose eightbytes fit the registers left
// in their banks goes there; one that doesn't fit goes whole to the stack and
// leaves both banks to the operands after it. MEMORY records always go to the stack.
struct pair { double d; uint32_t u; };              // SSE, INTEGER
struct words { int64_t x; int64_t y; };              // INTEGER, INTEGER
struct duo { double x; double y; };                  // SSE, SSE
struct vec3 { float x, y, z; };                      // SSE, SSE with a four-byte tail
struct trio { int16_t a, b, c; };                    // one six-byte INTEGER eightbyte
struct bytes3 { uint8_t a[3]; };                     // one three-byte INTEGER eightbyte
struct mixed { int32_t tag; float scale; double weight; }; // INTEGER, SSE
union int_or_float { float f; int32_t i; };          // INTEGER
struct big { int64_t a, b, c; double d; };           // MEMORY: over sixteen bytes
struct __attribute__((packed)) packed { uint8_t c; int32_t i; }; // MEMORY: unaligned
struct ipair { int32_t a; int64_t b; };

// Six integers fill the INTEGER registers: `x` goes to the stack and `y` takes the first SSE one.
uint32_t by_value(int32_t a, int32_t b, int32_t c, int32_t d, int32_t e, int32_t f, struct pair x, double y);
// The control: `x` fits, one register of each bank.
uint32_t by_value_fits(int32_t a, struct pair x, double y);
// Eight doubles fill the SSE registers: `x` and `w` go to the stack, `n` takes the first INTEGER one.
int32_t sse_full(double a, double b, double c, double d, double e, double f, double g, double h,
                 struct pair x, struct duo w, int32_t n, double tail);
// One INTEGER register is left: `w` needs two and goes to the stack; `f` takes the last one.
int64_t words_late(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, struct words w, int64_t f);
// Partial eightbytes, read exactly.
int32_t partial(struct vec3 v, struct trio t, struct bytes3 b, struct mixed m, union int_or_float u);
// MEMORY records, beside a register operand after each.
int64_t memory(struct big b, int8_t k, struct packed p, int32_t n);
// A record operand beside a MEMORY result's hidden destination and a registers result.
struct big scaled(struct big b, int8_t k);
struct pair pair_twice(struct pair p);
// A record C reads through a `const` pointer, and one it changes.
int64_t ipair_sum(const struct ipair *p);
void ipair_bump(struct ipair *p);

// Defined here: called through the side file's wrapper.
static inline int32_t trio_sum(struct trio t) { return t.a + t.b + t.c; }

// A record C hands back shorter than its struct: only the fields before `rest` are there,
// and reading one through the pointer reads no other byte.
struct shortened { int32_t kind; bool live; char rest[64]; };
static inline struct shortened *shortened_make(void) {
    uint8_t *r = malloc(offsetof(struct shortened, rest)), two = 2;
    memcpy(r + offsetof(struct shortened, kind), &(int32_t){7}, sizeof(int32_t));
    memcpy(r + offsetof(struct shortened, live), &two, 1);
    return (struct shortened *)r;
}

// Records holding pointers: an address is an INTEGER eightbyte, null or not.
struct span { const uint8_t *data; size_t len; };   // INTEGER, INTEGER
struct span span_tail(struct span s, size_t from);
int64_t span_sum(struct span s);

// A record C packs, holding an aligned record off its alignment.
struct __attribute__((packed)) tagged_ipair { uint8_t tag; struct ipair in; };
