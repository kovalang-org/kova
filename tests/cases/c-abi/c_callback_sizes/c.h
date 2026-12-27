#include <stddef.h>

struct totals { long long n; };
static inline void each(void (*visit)(struct totals *), struct totals *t) { visit(t); }
static inline size_t run(size_t (*value)(size_t), void (*put)(size_t *),
                         size_t (*first)(const size_t *, size_t)) {
    size_t n = 0;
    put(&n);
    return value(first(&n, 1));
}
