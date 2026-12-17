#include <stdint.h>

typedef uint8_t (*step_fn)(uint8_t);

static inline uint8_t step(uint8_t n) { return (uint8_t)(n + 1); }
static inline uint8_t skip(uint8_t n) { return (uint8_t)(n + 2); }
static inline __attribute__((ms_abi)) uint8_t odd(uint8_t n) { return n; }
