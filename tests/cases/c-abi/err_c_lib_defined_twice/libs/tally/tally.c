#include <stdint.h>

int32_t bump(int32_t x) { return x + 1; }

int32_t level(void) { return 3; }

int32_t shared(int32_t x) { return x; }

int32_t tally(int32_t x) { return shared(bump(x)) * level(); }
