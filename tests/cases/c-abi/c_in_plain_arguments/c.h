#include <stdbool.h>
#include <stdint.h>

typedef struct Pair {
    int64_t x;
    int64_t y;
} Pair;

static inline int64_t twice(int64_t n) { return n * 2; }
static inline double half(double n) { return n / 2; }
static inline bool flip(bool on) { return !on; }
static inline uint8_t next_byte(uint8_t n) { return n + 1; }
static inline int64_t sum(Pair p) { return p.x + p.y; }
static inline int64_t first(const int64_t *p) { return *p; }
static inline int64_t first_or(const int64_t *p, int64_t other) { return p ? *p : other; }

typedef int32_t (*Pair_op)(int32_t, int32_t);

static inline int32_t apply(Pair_op op, int32_t a, int32_t b) { return op ? op(a, b) : -1; }
