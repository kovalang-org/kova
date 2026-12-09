#include <stdint.h>

typedef int32_t (*step_fn)(int32_t);
static inline int32_t advance(int32_t n) { return n + 3; }
static inline step_fn get_step(void) { return advance; }
static inline int32_t invoke(step_fn step, int32_t n) { return step(n); }
