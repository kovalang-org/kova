#include <stdint.h>

struct __attribute__((packed, aligned(8))) sum_items {
    uint8_t tag;
    int64_t deltas[9];
    uint64_t sizes[9];
};
