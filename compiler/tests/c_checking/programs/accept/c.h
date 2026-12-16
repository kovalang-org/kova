// Functions of numbers, defined here and in `sums.c`, and numbers of `c.h`.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

enum level { LEVEL_LOW = 1, LEVEL_HIGH = 200 };
typedef unsigned long counter;
#define LIMIT (1 << 10)
#define NEGATIVE (-5)
#define RATIO 0.25
#define GREETING "hello"

static inline int32_t twice(int32_t x) { return 2 * x; }
static inline int64_t add3(int64_t a, int8_t b, uint16_t c) { return a + b + c; }
static inline void touch(void) {}
static inline bool is_even(int32_t x) { return x % 2 == 0; }
static inline size_t width(size_t n) { return n + 1; }
int64_t sum_ints(int32_t n, ...);
uint32_t mix(uint32_t a, uint8_t b);
