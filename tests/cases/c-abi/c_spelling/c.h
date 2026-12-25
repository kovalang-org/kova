#include <stdint.h>
#include <stdlib.h>

typedef struct Range {
    int32_t (*pick)(int32_t);
} Range;

static inline int32_t range_pick(const Range *r, int32_t n) { return r->pick(n); }
static inline void each(void (*f)(void *, int32_t), void *ctx) {
    f(ctx, 2);
    f(ctx, 3);
}
