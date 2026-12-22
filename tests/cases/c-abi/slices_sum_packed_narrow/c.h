#include <stdint.h>

struct __attribute__((packed)) sum_narrow {
    uint8_t tag;
    uint32_t words[9];
    int32_t deltas[9];
    uint16_t halves[9];
    int16_t steps[9];
    uint8_t pad;
    float parts[11];
    double wide[11];
};
