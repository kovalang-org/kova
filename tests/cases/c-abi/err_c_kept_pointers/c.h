#include <stddef.h>
#include <stdint.h>
static inline void fill(uint8_t *p, size_t len) {
    for (size_t i = 0; i < len; i++) p[i] = 0;
}
