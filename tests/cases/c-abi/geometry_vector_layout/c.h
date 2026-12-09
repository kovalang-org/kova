#include <stdint.h>

struct pair { uint16_t x, y; };
struct vertex { float x, y, z; };
struct color { double x, y, z, w; };

struct packet {
    uint8_t marker;
    struct pair uv;
    struct vertex p;
    struct color rgba;
    uint8_t tail;
};
