// Definitions with a symbol, which `vendor/use.c` includes too.
#include <stdint.h>

int32_t calls;

int32_t twice(int32_t x) { return 2 * x; }

static inline int32_t quad(int32_t x) {
    calls += 1;
    return twice(twice(x));
}

static inline int32_t calls_so_far(void) { return calls; }

// Defined in `vendor/use.c`.
int32_t eight_times(int32_t x);
