#include <stdint.h>

typedef struct { int32_t x, y; } rec_t;
struct __attribute__((packed)) packet { uint8_t tag; uint32_t vals[4]; uint32_t grid[2][3]; rec_t recs[2]; };
