#include <stdint.h>

// Records holding a `long double`. One alone is X87: returned on the x87
// stack's top, passed on the stack. Beside another class in an eightbyte, or
// past sixteen bytes, the record is MEMORY.
struct ext { long double x; };
union ext_int { long double x; uint64_t n; };  // INTEGER over X87, then X87UP
union ext_real { long double x; double d; };   // X87 beside SSE
struct ext_pair { long double x; int32_t n; }; // over sixteen bytes
struct ext_words { uint64_t lo, hi; };
union ext_both { long double x; struct ext_words w; }; // INTEGER over X87 and X87UP

// `whole + quarters / 4 + 2^-60`: the last term needs the x87 format's 64-bit
// mantissa, so a value that went through a `double` loses it.
struct ext ext_make(int32_t whole, int32_t quarters);
// 1 when `v` is exactly what `ext_make(whole, quarters)` gives.
int32_t ext_check(struct ext v, int32_t whole, int32_t quarters);
struct ext ext_add(struct ext v, int32_t quarters);
// Seven integers and eight doubles fill both banks: `f9` and `v` go on the
// stack, then `k` still takes no register either.
struct ext ext_after(int64_t a1, int64_t a2, int64_t a3, int64_t a4, int64_t a5, int64_t a6, int64_t a7,
                     double f1, double f2, double f3, double f4, double f5, double f6, double f7, double f8,
                     double f9, struct ext v, int64_t k);
union ext_int ext_int_step(union ext_int u);
union ext_real ext_real_step(union ext_real u);
struct ext_pair ext_pair_step(struct ext_pair p);
union ext_both ext_both_step(union ext_both u);

typedef struct ext (*ext_fn)(struct ext v, int32_t quarters);
ext_fn ext_pointer(void);
// C calls a Kova entry through `f`: 0 when its result is right.
int32_t call_ext(ext_fn f);
typedef union ext_int (*ext_int_fn)(union ext_int u);
int32_t call_ext_int(ext_int_fn f);
