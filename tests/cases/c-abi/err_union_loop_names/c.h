#include <stdint.h>

struct pair {
    uint32_t xs[4];
    uint32_t ys[4];
};
union both {
    struct pair pair;
    uint32_t words[8];
};
struct frame {
    union both u;
    uint32_t tail[2];
};
