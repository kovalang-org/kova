// `errno` is a macro, and a global variable is a macro in some C libraries: both are read
// and written through a function.
#include <errno.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>

static inline int get_errno(void) { return errno; }
static inline void set_errno(int v) { errno = v; }

// A variable of `c.h`'s own, which only these functions reach.
static int parsed;
static inline void count_parse(void) { parsed += 1; }
static inline int parse_count(void) { return parsed; }

static inline uint32_t sum_of(const uint32_t *xs, size_t n) {
    uint32_t sum = 0;
    for (size_t i = 0; i < n; i++) sum += xs[i];
    return sum;
}
