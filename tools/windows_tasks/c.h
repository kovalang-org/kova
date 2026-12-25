#include <stdint.h>

// Sleeps on the thread that calls it, and gives `n` back.
int32_t nap(int32_t milliseconds, int32_t n);
