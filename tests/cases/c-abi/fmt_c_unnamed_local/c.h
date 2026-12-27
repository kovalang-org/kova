#include <stdint.h>

typedef struct { uint8_t x; } Point;

struct n {
    union { uint8_t h; uint8_t w[2]; } hw;
    union { uint8_t h; uint8_t w[2]; } sizes[2];
    struct { uint8_t x; } point;
    Point named;
    Point pair[2];
    struct { uint8_t x; } later;
    struct { uint8_t x; } points[2][2];
    enum { OFF = -1, ON } state;
    enum { NO = -1, YES } states[2];
};

// A name given after the struct: `later` can be written, though C declares it unnamed.
typedef __typeof__(((struct n *)0)->later) Later;
