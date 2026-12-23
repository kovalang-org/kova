#include <stdint.h>
#define LIMIT 7
struct inner { int32_t a; int32_t b; };
struct outer { struct inner part; int32_t tail; };
static inline int32_t twice(int32_t x) { return x * 2; }
static inline int32_t both(int32_t (*first)(int32_t), int32_t (*then)(int32_t)) { return then(first(3)); }
static inline int32_t tail(struct outer o) { return o.tail + o.part.a; }
