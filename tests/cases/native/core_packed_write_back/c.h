#include <stdint.h>
struct __attribute__((packed)) dense { uint8_t head; uint64_t value; uint8_t tail; uint32_t count; };
struct inner { uint32_t x; uint16_t y; };
struct __attribute__((packed)) wide { uint8_t head; uint64_t value; uint32_t count; struct inner in; uint32_t vals[3]; double f; };
