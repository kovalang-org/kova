#include <stdint.h>

int32_t shared(int32_t x) { return x + 2; }

int32_t more(int32_t x) { return shared(x) + 1; }
