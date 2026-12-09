#include "../c.h"

int32_t helper(int32_t x) { return x + 2; }

__attribute__((weak)) int32_t fallback(void) { return 2; }

int32_t step(int32_t n) { return n; }

int main(void) { return 0; }

int32_t tally;
