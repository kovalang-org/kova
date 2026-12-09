#include <stdbool.h>
#include <stdint.h>

struct __attribute__((packed)) float_lanes {
    uint8_t head;
    float narrow;
    uint8_t middle;
    double wide;
    uint8_t tail;
};

struct __attribute__((packed)) bit_lanes {
    uint8_t head;
    uint32_t narrow;
    uint8_t middle;
    uint64_t wide;
    uint8_t tail;
};

void clear_lanes(uint32_t *narrow, uint64_t *wide);
uint8_t *lane_window(bool cross);
void retire_lane_window(void);
