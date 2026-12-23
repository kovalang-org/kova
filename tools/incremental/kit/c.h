#include <stdint.h>
#define LIMIT 7
struct inner { int32_t a; int32_t b; };
struct outer { struct inner part; int32_t tail; };
static inline int32_t twice(int32_t x) { return x * 2; }
