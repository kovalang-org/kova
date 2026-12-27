#include <stdint.h>
#include <stddef.h>

struct __attribute__((packed)) packet { uint8_t tag; uint32_t vals[3]; };
void fill(uint32_t *p, size_t n);
