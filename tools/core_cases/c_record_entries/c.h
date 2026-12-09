#include <stddef.h>
#include <stdint.h>

// C records by value through function pointers, both ways: C calls the program's entries,
// and the program calls C's functions and its own entries through a pointer.
struct pair { double d; uint32_t u; };              // SSE, INTEGER
struct words { int64_t x; int64_t y; };             // INTEGER, INTEGER
struct duo { double x; double y; };                 // SSE, SSE
struct vec3 { float x, y, z; };                     // SSE, SSE with a four-byte tail
struct trio { int16_t a, b, c; };                   // one six-byte INTEGER eightbyte
struct big { int64_t a, b, c; double d; };          // MEMORY: over sixteen bytes

typedef uint32_t (*pair_fn)(struct pair p);
// Five integers leave one INTEGER register: `w` needs two and goes whole to the stack; `p`
// takes the last INTEGER register and the first SSE one; seven doubles fill the SSE
// registers; `du`, `n` and `g` go to the stack.
typedef int32_t (*crowded_fn)(int64_t a, int64_t b, int64_t c, int64_t d, int64_t e, struct words w, struct pair p,
                              double f1, double f2, double f3, double f4, double f5, double f6, double f7,
                              struct duo du, int64_t n, float g);
// A MEMORY record on the stack, then register operands and partial eightbytes.
typedef int64_t (*big_fn)(struct big b, int8_t k, struct trio t, struct vec3 v);

// Each calls `f` with fixed operands and returns what it returns.
uint32_t call_with(pair_fn f);
int32_t call_crowded(crowded_fn f);
int64_t call_big(big_fn f);

// Record results of each class, and a MEMORY result beside a MEMORY operand.
typedef struct pair (*pair_twice_fn)(struct pair p);
typedef struct words (*words_swap_fn)(struct words w);
typedef struct duo (*duo_neg_fn)(struct duo d);
typedef struct vec3 (*vec3_make_fn)(float x);
typedef struct trio (*trio_make_fn)(int16_t a);
typedef struct big (*big_scale_fn)(struct big b, int8_t k);

// 0 when every field of every result is what C expects; else the failing one's number.
int32_t call_results(pair_twice_fn p, words_swap_fn w, duo_neg_fn d, vec3_make_fn v, trio_make_fn t, big_scale_fn b);

// C's own, given to the program as pointers to call. Each checks its operands as the
// program's entries do and returns 0 (or a zero record) for a wrong one.
pair_fn get_take_pair(void);
crowded_fn get_crowded(void);
big_fn get_big(void);
pair_twice_fn get_pair_twice(void);
words_swap_fn get_words_swap(void);
duo_neg_fn get_duo_neg(void);
vec3_make_fn get_vec3_make(void);
trio_make_fn get_trio_make(void);
big_scale_fn get_big_scale(void);

// The program's exports, as C sees them; 0 when every result is right.
int32_t check_exports(void);

// C functions given `export fn` types: one the side file wraps, and one the program
// forwards to, after a text operand.
static inline struct words words_neg(struct words w) { return (struct words){-w.x, -w.y}; }
struct pair pair_after_text(const char *text, size_t len, struct pair p);

// An entry whose text operand, two C operands, comes before and between its records: a record
// on the stack after the text, then registers records on both sides of a second text.
typedef int64_t (*text_records_fn)(struct pair a, const char *t, size_t n, struct big b, const char *u, size_t m,
                                   struct words w, struct pair p);
int64_t call_text_records(text_records_fn f);
