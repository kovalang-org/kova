#include <stdint.h>

// Defined `inline`, and given a symbol in each C file that includes `c.h` by the declaration below.
inline int32_t doubled(int32_t x) { return 2 * x; }
extern int32_t doubled(int32_t x);

// Defined in each C file that includes `c.h`.
int32_t counter;

// Defined in `vendor/b.c`.
int32_t bump(void);
