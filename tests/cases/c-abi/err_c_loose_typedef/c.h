#include <stdint.h>

typedef uint32_t loose __attribute__((aligned(1)));
struct loosened { uint8_t tag; loose vals[3]; loose one; };
