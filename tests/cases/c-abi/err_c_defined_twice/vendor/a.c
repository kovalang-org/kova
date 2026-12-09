#include "../c.h"

int32_t helper(int32_t x) { return x + 1; }

__attribute__((weak)) int32_t fallback(void) { return 1; }

int32_t tally;
