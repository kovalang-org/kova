// A function pointer type, and a callback C hands a NULL or the address of one.
#include <stddef.h>
#include <stdint.h>

typedef uint32_t (*step_fn)(uint32_t);
typedef uint32_t (*take_fn)(const void *);

static inline uint32_t twice(uint32_t x) {
    return 2 * x;
}

static inline uint32_t give_null(take_fn f) {
    return f(NULL);
}

static inline uint32_t give_step(take_fn f) {
    static step_fn step = twice;
    return f(&step);
}
