// Only headers the compiler carries, which every target has.
#include <stdint.h>
// A `long`: 64 bits on Linux and macOS, 32 on Windows.
static inline long widen(int32_t x) { return x; }
